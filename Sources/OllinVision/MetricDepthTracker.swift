import Ollin
import CoreML
import CoreGraphics
import Foundation
import os

/// Depth in meters from one ordinary camera: any frame source (the webcam, a
/// playing video), one frame at a time, over a *metric* video depth model you
/// put on this Mac yourself. Where `DepthTracker` answers "nearer than" and
/// "farther than", this one answers how far, and it hands over the same
/// `RGBDFrame` a depth camera fills, so a sketch written for a depth camera
/// reads a webcam the same way.
///
/// ```swift
/// let webcam = Camera()
/// lazy var depth = MetricDepthTracker(webcam, modelAt: URL(fileURLWithPath:
///     "Models/DepthPro2/depthpro2-s_w4.mlpackage"))
/// override func draw() {
///     guard let rect = drawFrame(webcam) else { return }
///     if let meters = depth.meters(at: Vector2(mouseX, mouseY), in: rect) {
///         drawText(String(format: "%.2f m", meters), at: Vector2(mouseX, mouseY))
///     }
///     if let frame = depth.frame {                       // color, meters, the lens
///         camera(.intrinsic(frame.intrinsics))
///         drawPointCloud(frame.pointCloud(depthRange: 0.2...8, step: 2))
///     }
/// }
/// ```
///
/// **The model.** A Core ML package with a `frame` input (RGB in `0...1`, one
/// picture a step) and an `inverse_depth` output normalized by the focal
/// length, keeping the frames before in its own state; the reference's Vision
/// page names the model this was written against, its license, and where its
/// files come from. Nothing fetches it: it is yours to download. A package may
/// carry several input sizes; `inputWidth` names one, and without it the
/// smallest is taken, the one that keeps up with a camera. A larger size is
/// sharper and several times slower, which an export can afford.
///
/// **The lens.** Meters need the camera's focal length: a focal length ten
/// percent too long places everything ten percent too far. Say it when you
/// know it (`fieldOfView`, the vertical angle in radians, as `perspective`
/// takes it); otherwise the model's own field-of-view estimator reads it from
/// a session's first sixteen frames and keeps that answer, so the first moment
/// of meters settles and the rest holds. An estimate can be a tenth off or
/// more, so a lens you can measure is worth stating: `fieldOfView` is
/// settable, and a parameter driving it can be tuned against a tape measure
/// while the sketch runs. With no lens and no estimator, the tracker says so
/// through `unavailableReason`.
///
/// **What it reads.** The model reads a 16:9 picture. A source of another
/// shape is read through its centered crop of that shape (never squashed,
/// which would bend the distances), so `map` is clear and `meters(at:in:)` is
/// `nil` outside that crop, and `frame` *is* the crop.
///
/// The sky has no distance: it reads `.infinity` here and is left out of a
/// point cloud. Loading and availability behave like `DepthTracker`'s. The
/// first-ever load of each input size specializes the model for this Mac and
/// can take half a minute; later loads take a moment.
public final class MetricDepthTracker: VisionTracking, VisionAvailability, @unchecked Sendable {

    /// The name the field-of-view estimator is published under, looked for
    /// beside the depth package when no other place is named.
    static let fieldOfViewModelName = "depthpro2-fov_512x896.mlpackage"

    /// How many estimates the lens is settled from.
    static let fieldOfViewSamples = 16

    /// The loaded depth model and the session state it keeps between frames.
    private struct Loaded {
        var model: MLModel
        /// `nil` for a model exported to read each frame on its own.
        var session: MLState?
        var width: Int
        var height: Int
    }

    /// One analyzed frame's depth, kept whole for the meters reads.
    private struct Reading {
        /// The model's inverse depth, row-major from the top-left.
        var inverse: [Float]
        var width: Int
        var height: Int
        /// Meters are `metersScale / inverse`.
        var metersScale: Double
        /// The part of the source the model read, normalized with a top-left
        /// origin.
        var crop: CGRect
    }

    private struct State {
        var loaded: Loaded?
        var estimator: FieldOfViewEstimator?
        var loadTask: Task<Void, Never>?
        /// The estimator on its way: let go once a lens settles, it comes
        /// back when an estimate is wanted again.
        var estimatorTask: Task<Void, Never>?
        /// The lens the sketch stated, as a vertical field of view in radians.
        var stated: Double?
        /// The load stopped for want of a lens, and starts over once one is stated.
        var stoppedForLens = false
        var needsReset = true
        var reading: Reading?
        var mapBytes: MapBytes?
        var map: Image?
        var sourceFrame: Image?
        var frame: RGBDFrame?
        var wantsMap = false
        var wantsValues = false
        var wantsSourceFrame = false
        var wantsFrame = false
        /// The inverse depths `map` reads as `0` and `1`.
        var inverseRange: ClosedRange<Double>?
        var analyzedFrames = 0
        /// Vertical angles of the 16:9 crop, in degrees, one per estimate.
        var estimates: [Double] = []
        /// The vertical field of view of the whole source frame in use.
        var fieldOfView: Double?
    }
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())
    private let status = VisionStatus("metric depth")
    private let modelURL: URL
    private let estimatorURL: URL
    private let inputWidth: Int?

    /// Run a metric depth model over a source's frames, in the order they
    /// arrive.
    ///
    /// - Parameters:
    ///   - source: the frames to read: a camera, a playing video.
    ///   - url: the model, an `.mlpackage` or its compiled `.mlmodelc`.
    ///   - inputWidth: the width of the input size to run, one the package
    ///     carries; `nil` takes its smallest.
    ///   - fieldOfView: the source's vertical field of view in radians, when
    ///     you know the lens; `nil` estimates it from the first frames. It can
    ///     be stated or changed later through the property of the same name.
    ///   - estimator: the field-of-view estimator, for a source with no
    ///     stated lens; `nil` looks beside the depth package for the name the
    ///     estimator is published under.
    @MainActor
    public init(_ source: any FrameSource, modelAt url: URL, inputWidth: Int? = nil,
                fieldOfView: Double? = nil, fieldOfViewModelAt estimator: URL? = nil) {
        self.modelURL = url
        self.inputWidth = inputWidth
        self.estimatorURL = estimator ?? Self.estimatorBeside(url)
        lock.withLockUnchecked { $0.stated = fieldOfView }
        SourceAnalyzers.analyzer(for: source).register(self)
    }

    /// A tracker bound to no source, fed frames by hand (the tests).
    init(modelAt url: URL, inputWidth: Int? = nil, fieldOfView: Double? = nil,
         fieldOfViewModelAt estimator: URL? = nil) {
        self.modelURL = url
        self.inputWidth = inputWidth
        self.estimatorURL = estimator ?? Self.estimatorBeside(url)
        lock.withLockUnchecked { $0.stated = fieldOfView }
    }

    private static func estimatorBeside(_ url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(fieldOfViewModelName)
    }

    // MARK: Reading

    /// The most recent analyzed frame as color, depth in meters, and the lens
    /// that ties them together: what `pointCloud()`, `surface(atColumn:row:)`,
    /// `drawDepthScene`, and `lifted(through:)` all read. Its color is the part
    /// of the source the model read. `nil` before the first result; the first
    /// read arms it, so it can stay `nil` until the next analyzed frame.
    public var frame: RGBDFrame? {
        lock.withLockUnchecked { state in
            state.wantsFrame = true
            return state.frame
        }
    }

    /// The depth map from the most recent analyzed frame, white with alpha
    /// `0` far … `1` near, shaped like the source frame: draw it into the same
    /// rectangle as the frame and it lines up, clear where the model did not
    /// read. `nil` before the first result. The first read arms the
    /// conversion, so it can stay `nil` until the next analyzed frame.
    public var map: Image? {
        lock.withLockUnchecked { state in
            state.wantsMap = true
            return state.map
        }
    }

    /// The frame the most recent depth was computed *from*, lagging the live
    /// feed by the model's latency but in step with `map`. The first read arms
    /// the capture.
    public var sourceFrame: Image? {
        lock.withLockUnchecked { state in
            state.wantsSourceFrame = true
            return state.sourceFrame
        }
    }

    /// The distances `map` and `value(at:in:)` currently read as `1` (the
    /// lower bound, the nearest) and `0` (the upper bound, the farthest, which
    /// is `.infinity` while the sky is in view), in meters, or `nil` before the
    /// first result. It follows the scene slowly, like `DepthTracker.range`, so
    /// the picture never re-scales from one frame to the next.
    public var range: ClosedRange<Double>? {
        lock.withLockUnchecked { state -> ClosedRange<Double>? in
            guard let inverse = state.inverseRange, let reading = state.reading,
                  inverse.upperBound > 0 else { return nil }
            let near = reading.metersScale / inverse.upperBound
            let far = inverse.lowerBound > 0 ? reading.metersScale / inverse.lowerBound : .infinity
            return near...max(far, near)
        }
    }

    /// The source's vertical field of view in radians. Reading it gives the
    /// lens in use: the one you stated, or the estimate, which settles over a
    /// session's first sixteen frames and then holds; `nil` until there is
    /// one. Setting it states the lens, from the next analyzed frame on, and
    /// setting it to `nil` goes back to estimating (which changes nothing
    /// while an estimate is already in use).
    public var fieldOfView: Double? {
        get { lock.withLockUnchecked { $0.stated ?? $0.fieldOfView } }
        set {
            let restart = lock.withLockUnchecked { state -> Bool in
                let wasStated = state.stated != nil
                state.stated = newValue
                if newValue == nil, wasStated {
                    state.estimates = []
                    state.fieldOfView = nil
                }
                // A load that stopped for want of a lens has one now.
                guard newValue != nil, state.stoppedForLens else { return false }
                state.stoppedForLens = false
                state.loadTask = nil
                return true
            }
            if restart { status.recordSuccess() }
            if newValue == nil { bringEstimatorBack() }
        }
    }

    /// How many frames the model has read in this session.
    public var analyzedFrames: Int { lock.withLockUnchecked { $0.analyzedFrames } }

    /// Whether the model has finished loading. `false` covers both "still
    /// loading" and "failed"; `unavailableReason` tells the two apart.
    public var isLoaded: Bool { lock.withLockUnchecked { $0.loaded != nil } }

    /// Whether the model can run here: the file exists, loaded, carries the
    /// input size asked for, and has a lens to answer in meters with. When
    /// `false`, `unavailableReason` says why.
    public var isAvailable: Bool { status.isAvailable }
    /// Why the model can't run here, or `nil` when it can.
    public var unavailableReason: String? { status.reason }

    /// The distance in meters under `point` (a canvas point inside `rect`, the
    /// rectangle you drew the frame into), along the camera's viewing
    /// direction, from the most recent analyzed frame. `.infinity` where the
    /// scene has no distance (the sky); `nil` before the first result and
    /// outside the part of the frame the model read. Set `mirrored` when the
    /// frame is drawn flipped left-to-right.
    public func meters(at point: Vector2, in rect: Rectangle, mirrored: Bool = false) -> Double? {
        metersNormalized(at: VisionSpace.normalizedPoint(point, in: rect, mirrored: mirrored))
    }

    /// The distance in meters at a normalized point of the source frame
    /// (`0…1`, lower-left origin), the raw surface; most sketches want
    /// `meters(at:in:)`.
    public func metersNormalized(at point: Vector2) -> Double? {
        guard let reading = lock.withLockUnchecked({ $0.reading }) else { return nil }
        let crop = reading.crop
        let u = (point.x - crop.minX) / crop.width
        let v = ((1 - point.y) - crop.minY) / crop.height
        guard u >= 0, u <= 1, v >= 0, v <= 1 else { return nil }
        let col = min(Int(u * Double(reading.width)), reading.width - 1)
        let row = min(Int(v * Double(reading.height)), reading.height - 1)
        let inverse = Double(reading.inverse[row * reading.width + col])
        guard inverse.isFinite else { return nil }
        return inverse > 0 ? reading.metersScale / inverse : .infinity
    }

    /// The depth under `point` as `0` far … `1` near through `range`, the
    /// same reading `map` draws, for a sketch that wants a tone and not a
    /// distance; `0` before the first result and outside the part of the frame
    /// the model read. The first query arms the byte plane.
    public func value(at point: Vector2, in rect: Rectangle, mirrored: Bool = false) -> Double {
        valueNormalized(at: VisionSpace.normalizedPoint(point, in: rect, mirrored: mirrored))
    }

    /// The `0…1` depth at a normalized point (`0…1`, lower-left origin).
    public func valueNormalized(at point: Vector2) -> Double {
        let bytes = lock.withLockUnchecked { state -> MapBytes? in
            state.wantsValues = true
            return state.mapBytes
        }
        return bytes?.value(at: point) ?? 0
    }

    /// Start a new session on the next frame: the model forgets the frames it
    /// has seen, and an estimated lens is estimated again from the frames that
    /// follow (a stated one stays). For when the camera moves to a different
    /// scene, or a clip starts over, which then reads as it did the first time.
    public func reset() {
        lock.withLockUnchecked { state in
            state.needsReset = true
            state.inverseRange = nil
            state.analyzedFrames = 0
            if state.stated == nil {
                state.estimates = []
                state.fieldOfView = nil
            }
        }
        bringEstimatorBack()
    }

    /// Load the estimator again when an estimate is wanted and it was let go.
    private func bringEstimatorBack() {
        lock.withLockUnchecked { state in
            guard state.stated == nil, state.estimates.count < Self.fieldOfViewSamples,
                  state.estimator == nil, state.loaded != nil, state.estimatorTask == nil else { return }
            state.estimatorTask = Task.detached { [weak self] in
                guard let self else { return }
                await self.loadEstimator()
                self.lock.withLockUnchecked { $0.estimatorTask = nil }
            }
        }
    }

    /// The estimator's return, for a caller that must not read a frame before
    /// it is back (an export, a test).
    func estimatorReady() async {
        await lock.withLockUnchecked { $0.estimatorTask }?.value
    }

    // MARK: VisionTracking

    func analyze(_ cgImage: CGImage, size: CGSize) async {
        guard status.isAvailable else { return }
        guard var loaded = lock.withLockUnchecked({ $0.loaded }) else {
            _ = ensureLoading()
            return
        }
        let reset = lock.withLockUnchecked { state -> Bool in
            defer { state.needsReset = false }
            return state.needsReset
        }
        if reset, loaded.session != nil {
            // A new session is a new state: the model keeps its earlier frames there.
            loaded.session = loaded.model.makeState()
            let session = loaded.session
            lock.withLockUnchecked { $0.loaded?.session = session }
        }
        let geometry = InputGeometry(sourceWidth: cgImage.width, sourceHeight: cgImage.height,
                                     width: loaded.width, height: loaded.height)
        do {
            guard let focal = try focalLength(for: cgImage) else {
                // No estimate yet (the camera is still black): nothing in
                // meters to publish, and nothing for the model to remember.
                return
            }
            let inverse = try Self.predict(cgImage, geometry: geometry, with: loaded)
            status.recordSuccess()
            publish(inverse, from: cgImage, geometry: geometry, focal: focal, reset: reset)
        } catch let error as VisionError {
            // The model answered wrongly, which is not a bad frame: say so.
            status.markUnavailable(error.description)
        } catch {
            status.recordFailure(error)
        }
    }

    /// On an export's clock the models are loaded before the first frame is
    /// read, rather than letting frames pass by while they load.
    func prepare(for cgImage: CGImage) async {
        guard status.isAvailable else { return }
        await ensureLoading().value
        await estimatorReady()
    }

    /// The focal length in pixels of the source frame: the stated one, or the
    /// estimate so far, adding this frame to it until it has settled. `nil`
    /// while there is no estimate at all.
    private func focalLength(for cgImage: CGImage) throws -> Double? {
        let height = Double(cgImage.height)
        let (stated, estimator, count) = lock.withLockUnchecked {
            ($0.stated, $0.estimator, $0.estimates.count)
        }
        if let stated {
            return 0.5 * height / tan(stated / 2)
        }
        if count < Self.fieldOfViewSamples, let estimator, !Self.isBlack(cgImage) {
            let degrees = try estimator.verticalFieldOfView(of: cgImage)
            let settled = lock.withLockUnchecked { state -> Bool in
                state.estimates.append(degrees)
                return state.estimates.count >= Self.fieldOfViewSamples
            }
            // Settled: the estimator has done its work, so let its memory go.
            if settled { lock.withLockUnchecked { $0.estimator = nil } }
        }
        let estimates = lock.withLockUnchecked { $0.estimates }
        guard let degrees = Self.lowerMedian(estimates) else { return nil }
        // The estimator reads the centered 16:9 crop; a crop keeps the focal length.
        let cropHeight = min(height, Double(cgImage.width) * 9 / 16)
        return 0.5 * cropHeight / tan(degrees * .pi / 360)
    }

    /// The middle value, the lower of the two for an even count.
    static func lowerMedian(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[(values.count - 1) / 2]
    }

    /// Whether a frame is black all over, as a covered or starting camera's
    /// is: no evidence of a lens, so it adds no estimate.
    static func isBlack(_ cgImage: CGImage) -> Bool {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drew = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drew else { return false }
        for index in stride(from: 0, to: pixels.count, by: 4)
        where max(pixels[index], pixels[index + 1], pixels[index + 2]) > 8 {
            return false
        }
        return true
    }

    /// Where the model's picture sits in the source: the source scaled to
    /// cover the input and cropped at the center.
    struct InputGeometry {
        var width: Int
        var height: Int
        /// Source pixels to input pixels.
        var scale: Double
        /// The part of the source the model reads, in source pixels from the
        /// top-left.
        var crop: CGRect
        /// The same part, normalized.
        var normalizedCrop: CGRect

        /// What turns the model's answer into meters, for a lens of `focal`
        /// pixels of the source: the model's inverse depth is normalized by
        /// the focal length over the width, both in its own pixels, so meters
        /// are this over the inverse depth.
        func metersScale(focal: Double) -> Double {
            focal * scale / Double(width)
        }

        init(sourceWidth: Int, sourceHeight: Int, width: Int, height: Int) {
            self.width = width
            self.height = height
            let sw = Double(max(sourceWidth, 1)), sh = Double(max(sourceHeight, 1))
            scale = max(Double(width) / sw, Double(height) / sh)
            let cropWidth = min(Double(width) / scale, sw)
            let cropHeight = min(Double(height) / scale, sh)
            crop = CGRect(x: (sw - cropWidth) / 2, y: (sh - cropHeight) / 2,
                          width: cropWidth, height: cropHeight)
            normalizedCrop = CGRect(x: crop.minX / sw, y: crop.minY / sh,
                                    width: cropWidth / sw, height: cropHeight / sh)
        }
    }

    /// One step of the model: the source's centered crop on its input, the
    /// session state carried through, one plane of inverse depth out.
    private static func predict(_ cgImage: CGImage, geometry: InputGeometry,
                                with loaded: Loaded) throws -> [Float] {
        let width = geometry.width, height = geometry.height
        let scaledWidth = Double(cgImage.width) * geometry.scale
        let scaledHeight = Double(cgImage.height) * geometry.scale
        let placed = CGRect(x: (Double(width) - scaledWidth) / 2,
                            y: (Double(height) - scaledHeight) / 2,
                            width: scaledWidth, height: scaledHeight)
        let frame = try PlanarInput.array(from: cgImage, placedIn: placed, width: width, height: height)
        let input = try MLDictionaryFeatureProvider(
            dictionary: ["frame": MLFeatureValue(multiArray: frame)])
        let output = try loaded.session.map { try loaded.model.prediction(from: input, using: $0) }
            ?? loaded.model.prediction(from: input)
        guard let plane = output.featureValue(for: "inverse_depth")?.multiArrayValue,
              plane.count == width * height else {
            throw VisionError.unavailable("The model produced no depth map.")
        }
        return PlanarInput.floats(from: plane)
    }

    /// Turn one plane of inverse depth into everything the sketch reads.
    private func publish(_ inverse: [Float], from cgImage: CGImage, geometry: InputGeometry,
                         focal: Double, reset: Bool) {
        let width = geometry.width, height = geometry.height
        // The focal length in the model's own pixels, and what turns its
        // focal-normalized inverse depth into meters.
        let modelFocal = focal * geometry.scale
        let metersScale = geometry.metersScale(focal: focal)
        let (wantsMap, wantsValues, wantsSourceFrame, wantsFrame, previous) = lock.withLockUnchecked {
            ($0.wantsMap, $0.wantsValues, $0.wantsSourceFrame, $0.wantsFrame, $0.inverseRange)
        }
        let range = DepthTracker.followedRange(of: inverse, after: reset ? nil : previous)

        var mapBytes: MapBytes?
        var map: Image?
        if wantsMap || wantsValues {
            let bytes = DepthTracker.bytes(from: inverse, range: range)
            mapBytes = Self.padded(bytes, width: width, height: height,
                                   toSourceWidth: cgImage.width, sourceHeight: cgImage.height)
        }
        if wantsMap, let mapBytes {
            map = SegmentationImages.matteImage(fromGray: mapBytes.bytes,
                                                width: mapBytes.width, height: mapBytes.height)
        }
        var frame: RGBDFrame?
        if wantsFrame {
            let meters = inverse.map { value -> Float in
                value > 0 ? Float(metersScale) / value : .infinity
            }
            let color = cgImage.cropping(to: geometry.crop.integral) ?? cgImage
            let intrinsics = CameraIntrinsics(fx: modelFocal, fy: modelFocal,
                                              cx: Double(width) / 2, cy: Double(height) / 2,
                                              width: width, height: height)
            frame = RGBDFrame(color: Image(cgImage: color), depth: meters, confidence: nil,
                              depthWidth: width, depthHeight: height, intrinsics: intrinsics)
        }
        let sourceFrame = wantsSourceFrame ? Image(cgImage: cgImage) : nil
        let reading = Reading(inverse: inverse, width: width, height: height,
                              metersScale: metersScale, crop: geometry.normalizedCrop)
        let fieldOfView = 2 * atan(0.5 * Double(cgImage.height) / focal)
        lock.withLockUnchecked { state in
            state.reading = reading
            state.inverseRange = range
            if state.stated == nil { state.fieldOfView = fieldOfView }
            state.analyzedFrames += 1
            if wantsMap || wantsValues { state.mapBytes = mapBytes }
            if wantsMap { state.map = map }
            if wantsFrame { state.frame = frame }
            if wantsSourceFrame { state.sourceFrame = sourceFrame }
        }
    }

    /// The model's plane set into a plane of the source's own shape, zero
    /// (far, and clear in `map`) where the model did not read: the bands above
    /// and below a 4:3 source, the sides of a wider one.
    static func padded(_ bytes: [UInt8], width: Int, height: Int,
                       toSourceWidth sourceWidth: Int, sourceHeight: Int) -> MapBytes {
        let sourceAspect = Double(max(sourceWidth, 1)) / Double(max(sourceHeight, 1))
        let fullWidth = max(width, Int((Double(height) * sourceAspect).rounded()))
        let fullHeight = max(height, Int((Double(width) / sourceAspect).rounded()))
        guard fullWidth > width || fullHeight > height else {
            return MapBytes(bytes: bytes, width: width, height: height)
        }
        // One of the two is the plane's own; the other grew to the source's shape.
        let outWidth = fullHeight > height ? width : fullWidth
        let outHeight = fullHeight > height ? fullHeight : height
        let left = (outWidth - width) / 2, top = (outHeight - height) / 2
        var out = [UInt8](repeating: 0, count: outWidth * outHeight)
        out.withUnsafeMutableBufferPointer { destination in
            bytes.withUnsafeBufferPointer { source in
                for row in 0..<height {
                    let from = UnsafeBufferPointer(rebasing: source[(row * width)..<((row + 1) * width)])
                    let start = (row + top) * outWidth + left
                    _ = UnsafeMutableBufferPointer(rebasing: destination[start..<(start + width)])
                        .update(fromContentsOf: from)
                }
            }
        }
        return MapBytes(bytes: out, width: outWidth, height: outHeight)
    }

    // MARK: Loading

    /// The one background load, started by the first frame.
    @discardableResult
    func ensureLoading() -> Task<Void, Never> {
        lock.withLockUnchecked { state in
            if let task = state.loadTask { return task }
            let task = Task.detached { [weak self] in
                guard let self else { return }
                await self.load()
            }
            state.loadTask = task
            return task
        }
    }

    /// One input size a package carries, by the name of its function.
    struct InputSize: Equatable {
        var function: String
        var width: Int
        var height: Int
    }

    /// The input sizes among a package's function names (`res_<W>x<H>`),
    /// smallest first.
    static func inputSizes(in functions: [String]) -> [InputSize] {
        functions.compactMap { name -> InputSize? in
            guard name.hasPrefix("res_") else { return nil }
            let parts = name.dropFirst(4).split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
            return InputSize(function: name, width: parts[0], height: parts[1])
        }
        .sorted { ($0.width * $0.height, $0.width) < ($1.width * $1.height, $1.width) }
    }

    private func load() async {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            status.markUnavailable(
                "Model file not found: \(modelURL.path). This model is not fetched; put it there yourself.")
            return
        }
        // Meters need a lens; say so before the long load, not after it.
        let isStated = lock.withLockUnchecked { $0.stated != nil }
        if !isStated, !FileManager.default.fileExists(atPath: estimatorURL.path) {
            lock.withLockUnchecked { $0.stoppedForLens = true }
            status.markUnavailable(
                "No lens to answer in meters with: pass fieldOfView:, or put the field-of-view "
                + "estimator at \(estimatorURL.path).")
            return
        }
        do {
            let compiled = try await ModelTracker.compiledModelURL(for: modelURL)
            let sizes = Self.inputSizes(in: try await MLModelAsset(url: compiled).functionNames)
            var function: String?
            if let inputWidth {
                if let size = sizes.first(where: { $0.width == inputWidth }) {
                    function = size.function
                } else if !sizes.isEmpty {
                    let widths = sizes.map { String($0.width) }.joined(separator: ", ")
                    status.markUnavailable(
                        "The model at \(modelURL.path) has no input \(inputWidth) wide; it has \(widths).")
                    return
                }
            } else {
                function = sizes.first?.function
            }
            // Wherever the system runs it best. Measured on an M2: the Neural
            // Engine matches the GPU at the smallest input size and leaves the
            // GPU to the sketch's own drawing.
            let model = try await ModelLoader.shared.load(contentsOf: compiled, computeUnits: .all,
                                                          functionName: function)
            let description = model.modelDescription
            guard let shape = description.inputDescriptionsByName["frame"]?.multiArrayConstraint?.shape,
                  shape.count == 4, shape[1].intValue == 3,
                  description.outputDescriptionsByName["inverse_depth"] != nil else {
                status.markUnavailable(
                    "The model at \(modelURL.path) isn't a metric depth model (no frame input or inverse_depth output).")
                return
            }
            let height = shape[2].intValue, width = shape[3].intValue
            if let inputWidth, inputWidth != width {
                status.markUnavailable(
                    "The model at \(modelURL.path) has no input \(inputWidth) wide; it has \(width).")
                return
            }
            let session = description.stateDescriptionsByName.isEmpty ? nil : model.makeState()
            if lock.withLockUnchecked({ $0.stated == nil }) {
                guard await loadEstimator() else { return }
            }
            let loaded = Loaded(model: model, session: session, width: width, height: height)
            lock.withLockUnchecked { $0.loaded = loaded }
            // The lens may have been given back to the estimator meanwhile.
            bringEstimatorBack()
        } catch {
            status.markUnavailable(
                "The model at \(modelURL.path) couldn't load: \(error.localizedDescription)")
        }
    }

    /// Load the field-of-view estimator; `false` when it could not be, with
    /// the reason left in `unavailableReason`.
    @discardableResult
    private func loadEstimator() async -> Bool {
        do {
            let compiled = try await ModelTracker.compiledModelURL(for: estimatorURL)
            // Sixteen reads and it is let go, so it takes the faster device.
            let model = try await ModelLoader.shared.load(contentsOf: compiled, computeUnits: .cpuAndGPU)
            guard let estimator = FieldOfViewEstimator(model) else {
                status.markUnavailable(
                    "The model at \(estimatorURL.path) isn't a field-of-view estimator (no frame input or fov output).")
                return false
            }
            lock.withLockUnchecked { $0.estimator = estimator }
            return true
        } catch {
            status.markUnavailable(
                "The field-of-view estimator at \(estimatorURL.path) couldn't load: \(error.localizedDescription)")
            return false
        }
    }
}

/// The field-of-view estimator: one picture in, the two angles of its view
/// out, in degrees.
struct FieldOfViewEstimator: @unchecked Sendable {
    let model: MLModel
    let width: Int
    let height: Int

    init?(_ model: MLModel) {
        let description = model.modelDescription
        guard let shape = description.inputDescriptionsByName["frame"]?.multiArrayConstraint?.shape,
              shape.count == 4, shape[1].intValue == 3,
              description.outputDescriptionsByName["fov"] != nil else { return nil }
        self.model = model
        height = shape[2].intValue
        width = shape[3].intValue
    }

    /// The vertical field of view, in degrees, of the frame's centered 16:9
    /// crop. The estimator reads that crop resized to its own input, which is
    /// a shade narrower than 16:9 (its sides are multiples of 32), as the
    /// pictures it learned from were.
    func verticalFieldOfView(of cgImage: CGImage) throws -> Double {
        let aspect = 16.0 / 9.0
        let sourceWidth = Double(cgImage.width), sourceHeight = Double(cgImage.height)
        let cropWidth = min(sourceWidth, sourceHeight * aspect)
        let cropHeight = min(sourceHeight, sourceWidth / aspect)
        let crop = CGRect(x: (sourceWidth - cropWidth) / 2, y: (sourceHeight - cropHeight) / 2,
                          width: cropWidth, height: cropHeight).integral
        guard let cropped = cgImage.cropping(to: crop),
              let rgba = SegmentationImages.colorRGBABytes(from: cropped) else {
            throw VisionError.unavailable("The frame could not be read for the field-of-view estimator.")
        }
        let planes = TriangleResize.planar(rgba, width: cropped.width, height: cropped.height,
                                           toWidth: width, height: height)
        let frame = try PlanarInput.array(fromPlanar: planes, width: width, height: height)
        let output = try model.prediction(from: MLDictionaryFeatureProvider(
            dictionary: ["frame": MLFeatureValue(multiArray: frame)]))
        guard let angles = output.featureValue(for: "fov")?.multiArrayValue, angles.count == 2,
              angles[1].doubleValue.isFinite, angles[1].doubleValue > 0 else {
            throw VisionError.unavailable("The field-of-view estimator gave no field of view.")
        }
        return angles[1].doubleValue
    }
}

/// A picture as the planar half-float array a model's `frame` input takes:
/// red, green, and blue planes of `0...1`, row-major from the top-left.
enum PlanarInput {

    /// Every byte as the half float it stands for.
    private static let halves: [Float16] = (0...255).map { Float16(Float($0) / 255) }

    /// Draw `cgImage` into a `width` by `height` picture at `placed` (which
    /// may reach past the picture, cropping it) and split it into planes.
    static func array(from cgImage: CGImage, placedIn placed: CGRect,
                      width: Int, height: Int) throws -> MLMultiArray {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drew = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(cgImage, in: placed)
            return true
        }
        guard drew else {
            throw VisionError.unavailable("The frame could not be drawn for the depth model.")
        }
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)],
                                     dataType: .float16)
        let count = width * height
        array.withUnsafeMutableBufferPointer(ofType: Float16.self) { planes, _ in
            rgba.withUnsafeBufferPointer { pixels in
                halves.withUnsafeBufferPointer { table in
                    for index in 0..<count {
                        planes[index] = table[Int(pixels[index * 4])]
                        planes[count + index] = table[Int(pixels[index * 4 + 1])]
                        planes[2 * count + index] = table[Int(pixels[index * 4 + 2])]
                    }
                }
            }
        }
        return array
    }

    /// Three planes of `0...1` floats, already at the model's size.
    static func array(fromPlanar planes: [Float], width: Int, height: Int) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: height), NSNumber(value: width)],
                                     dataType: .float16)
        array.withUnsafeMutableBufferPointer(ofType: Float16.self) { destination, _ in
            for index in 0..<min(destination.count, planes.count) {
                destination[index] = Float16(planes[index])
            }
        }
        return array
    }

    /// A model's output plane as floats, whatever it is stored as and however
    /// its rows are padded.
    static func floats(from array: MLMultiArray) -> [Float] {
        let count = array.count
        let strides = array.strides.map(\.intValue)
        let shape = array.shape.map(\.intValue)
        // Rows packed end to end: the last axis steps by one and each axis
        // before it by the size of everything after it.
        var packed = true
        var expected = 1
        for axis in stride(from: shape.count - 1, through: 0, by: -1) {
            if strides[axis] != expected { packed = false }
            expected *= shape[axis]
        }
        if packed, array.dataType == .float16 {
            return array.withUnsafeBufferPointer(ofType: Float16.self) { $0.prefix(count).map { Float($0) } }
        }
        if packed, array.dataType == .float32 {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(count)) }
        }
        return (0..<count).map { array[$0].floatValue }
    }
}

/// A picture resized through a triangle filter that widens with the reduction,
/// so a smaller copy averages what it covers instead of skipping it: the
/// antialiased bilinear resize a model trained on such pictures expects.
enum TriangleResize {

    /// The taps every output sample reads along one axis: the same number for
    /// each, so the weights sit in one flat run, zero where a sample has fewer.
    private struct Axis {
        /// The first source index each output sample reads.
        var first: [Int]
        /// Taps per output sample.
        var count: Int
        /// `count` weights per output sample, summing to one.
        var weights: [Float]
    }

    private static func axis(from source: Int, to target: Int) -> Axis {
        let scale = Double(source) / Double(target)
        let support = max(scale, 1)
        let count = Int((2 * support).rounded(.up)) + 1
        var first = [Int](repeating: 0, count: target)
        var weights = [Float](repeating: 0, count: target * count)
        for index in 0..<target {
            let center = (Double(index) + 0.5) * scale
            let low = min(max(Int((center - support + 0.5).rounded(.down)), 0), source - 1)
            let high = min(Int((center + support + 0.5).rounded(.down)), source)
            first[index] = low
            var total: Float = 0
            for tap in low..<max(high, low + 1) where tap - low < count {
                let weight = Float(max(1 - abs((Double(tap) + 0.5 - center) / support), 0))
                weights[index * count + tap - low] = weight
                total += weight
            }
            if total > 0 {
                for tap in 0..<count { weights[index * count + tap] /= total }
            } else {
                weights[index * count] = 1
            }
        }
        return Axis(first: first, count: count, weights: weights)
    }

    /// RGBA8 pixels resized to `toWidth` by `height`, as three planes of
    /// `0...1` floats (red, green, blue), row-major from the top-left.
    static func planar(_ rgba: [UInt8], width: Int, height: Int,
                       toWidth: Int, height toHeight: Int) -> [Float] {
        guard width > 0, height > 0, toWidth > 0, toHeight > 0,
              rgba.count >= width * height * 4 else {
            return [Float](repeating: 0, count: 3 * max(toWidth, 0) * max(toHeight, 0))
        }
        let columns = axis(from: width, to: toWidth)
        let rows = axis(from: height, to: toHeight)
        // Across first, keeping every source row, the three channels side by
        // side; then down, into planes. Plain loops over raw memory: this runs
        // on every frame while a lens settles, in debug builds too.
        var across = [Float](repeating: 0, count: height * toWidth * 3)
        rgba.withUnsafeBufferPointer { pixels in
            across.withUnsafeMutableBufferPointer { out in
                columns.first.withUnsafeBufferPointer { first in
                    columns.weights.withUnsafeBufferPointer { weights in
                        let taps = columns.count
                        var y = 0
                        while y < height {
                            let row = y * width
                            var x = 0
                            while x < toWidth {
                                var red: Float = 0, green: Float = 0, blue: Float = 0
                                let start = first[x]
                                var tap = 0
                                while tap < taps {
                                    let weight = weights[x * taps + tap]
                                    if weight != 0 {
                                        let pixel = (row + min(start + tap, width - 1)) * 4
                                        red += weight * Float(pixels[pixel])
                                        green += weight * Float(pixels[pixel + 1])
                                        blue += weight * Float(pixels[pixel + 2])
                                    }
                                    tap += 1
                                }
                                let index = (y * toWidth + x) * 3
                                out[index] = red
                                out[index + 1] = green
                                out[index + 2] = blue
                                x += 1
                            }
                            y += 1
                        }
                    }
                }
            }
        }
        let plane = toWidth * toHeight
        var planes = [Float](repeating: 0, count: 3 * plane)
        across.withUnsafeBufferPointer { source in
            planes.withUnsafeMutableBufferPointer { out in
                rows.first.withUnsafeBufferPointer { first in
                    rows.weights.withUnsafeBufferPointer { weights in
                        let taps = rows.count
                        var y = 0
                        while y < toHeight {
                            let start = first[y]
                            var x = 0
                            while x < toWidth {
                                var red: Float = 0, green: Float = 0, blue: Float = 0
                                var tap = 0
                                while tap < taps {
                                    let weight = weights[y * taps + tap]
                                    if weight != 0 {
                                        let index = (min(start + tap, height - 1) * toWidth + x) * 3
                                        red += weight * source[index]
                                        green += weight * source[index + 1]
                                        blue += weight * source[index + 2]
                                    }
                                    tap += 1
                                }
                                let index = y * toWidth + x
                                out[index] = red / 255
                                out[plane + index] = green / 255
                                out[2 * plane + index] = blue / 255
                                x += 1
                            }
                            y += 1
                        }
                    }
                }
            }
        }
        return planes
    }
}
