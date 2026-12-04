import Ollin
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import os
#if os(macOS)
import AppKit
#endif

/// The Mac's camera as a frame source for a sketch: the built-in FaceTime
/// camera, a Continuity Camera iPhone, or an external webcam. Create one in
/// `setup()`, `start()` it, then draw `frame` in `draw()`. Attach a tracker
/// (`FaceTracker`, and the ones to come) to the same camera to get recognition
/// over the live feed.
///
/// ```swift
/// let camera = Camera()
/// override func setup() { try? camera.start() }
/// override func draw() {
///     if let frame = camera.frame { drawImage(frame, in: bounds) }
/// }
/// ```
///
/// Using the camera needs the user's permission; `start()` requests it the first
/// time. Until it's granted, `frame` stays `nil`.
@MainActor
public final class Camera: FrameSource, VideoFeed {

    /// Which camera to use. `.default` is the system's default video device (the
    /// built-in camera on most Macs); the rest pick the first device of a kind,
    /// and the default when none of that kind is connected. None of them is
    /// ever the Ollin Camera, the virtual camera sketches publish to: reading
    /// it would show its test card, or the sketch's own frames.
    public enum Device: Sendable {
        case `default`
        case builtIn
        /// A nearby iPhone acting as a Continuity Camera.
        case continuity
        /// An external USB/Thunderbolt webcam.
        case external
        /// The Desk View camera (the downward-angled view a Continuity Camera offers).
        case deskView
    }

    /// Whether capture is currently running.
    public var isRunning: Bool { phase == .running }

    /// Where a start stands. `asking` is a start waiting on the system's
    /// prompt: the answer belongs to it, and only while it still stands.
    private enum Phase { case stopped, asking, running }
    private var phase = Phase.stopped

    /// Whether the feed shows the world as it happens (`VideoFeed`): `true`
    /// while the camera runs.
    public var isLive: Bool { isRunning }

    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "co.eavl.ollin.vision.camera")
    private let store = FrameStore()
    private let device: Device

    /// The analysis tap (`FrameSource`). The capture delegate reads it on the
    /// capture queue, so the live value crosses through a locked box.
    public var frameTap: FrameTap? {
        didSet {
            let tap = frameTap
            tapStore.withLock { $0.value = tap }
        }
    }
    private let tapStore = OSAllocatedUnfairLock<Held<FrameTap?>>(initialState: Held(nil))

    private var delegate: CameraCaptureDelegate?
    private var configured = false
    /// Holds the capture session and the app-termination observer so both the
    /// `@Sendable` observer block and the nonisolated `deinit` can stop the
    /// pipeline off the main actor (see `Teardown`).
    private let teardown: Teardown

    // Cache the wrapped `Image` so repeated `frame` reads in one draw don't
    // rebuild it; a new capture (new `CGImage`) invalidates the cache.
    private var cachedImage: Image?
    private var cachedFrameID: ObjectIdentifier?

    /// Create a camera bound to `device` (the default video device by default).
    public init(_ device: Device = .default) {
        self.device = device
        self.teardown = Teardown(session)
        // Stop the capture pipeline before the app tears down. On quit the CoreImage
        // frame conversions (and any other Metal/CoreML work sharing the GPU) are
        // otherwise still in flight while the process deallocates, which races on
        // shared framework state and can crash. `stopRunning()` is synchronous, so
        // the capture queue is drained before termination proceeds.
        #if os(macOS)
        teardown.observer = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [teardown] _ in
            teardown.stop()
        }
        #endif
    }

    deinit { teardown.dispose() }

    /// Begin capturing. Gates on camera permission the same way the microphone
    /// does: if it's already granted, capture starts now; if it hasn't been asked,
    /// the system prompts and capture starts once the user allows it; if it's
    /// denied, nothing starts and `unavailableReason` says so (`frame` stays
    /// `nil`). It throws for what it can see for itself, which is everything
    /// the granted path reaches; anything that goes wrong after the prompt has
    /// returned lands in `unavailableReason` instead, since by then there is no
    /// caller left to throw to.
    ///
    /// Under `--photo` it throws before touching the device: the flag asks for
    /// the bundled picture instead of the room, so a run with it never films
    /// whoever is at the machine, even from a sketch that starts a `Camera`
    /// itself rather than through `Camera.orStill`.
    public func start() throws {
        // A start that is already waiting on the prompt is the start.
        guard phase == .stopped else { return }
        if Camera.photoOnly {
            throw VisionError.unavailable("the camera stays closed under --photo")
        }
        unavailableReason = nil
        isRefused = false
        switch Camera.authorizationStatus() {
        case .authorized:
            try configureAndRun()
        case .notDetermined:
            phase = .asking
            Camera.requestAccess { granted in
                Task { @MainActor in
                    // The answer belongs to the start that is waiting on it.
                    // A `stop()` since then called that start off, and a
                    // second answer to one prompt finds the camera running.
                    guard self.phase == .asking else { return }
                    self.phase = .stopped
                    guard granted else {
                        self.unavailableReason = "camera access was refused"
                        self.isRefused = true
                        return
                    }
                    // The prompt has already returned, so there is nobody left
                    // to throw to. The same failure that reaches the caller on
                    // the granted path is written down here instead of lost.
                    do { try self.configureAndRun() }
                    catch { self.unavailableReason = "\(error)" }
                }
            }
        default:
            unavailableReason = "camera access is denied or restricted for this app"
            isRefused = true
        }
    }

    /// Whether this run asked for the bundled picture instead of the room
    /// (`--photo` on launch), read once from the arguments. The tests set it,
    /// since the arguments cannot be.
    package static var photoOnly = CommandLine.arguments.contains("--photo")

    /// Where the permission stands, and the call that puts the system's prompt
    /// up. The tests replace both: a test must never put a real prompt on
    /// somebody's screen, or wait on the answer to one.
    package static var authorizationStatus: () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .video)
    }
    package static var requestAccess: (@escaping @Sendable (Bool) -> Void) -> Void = { answer in
        AVCaptureDevice.requestAccess(for: .video, completionHandler: answer)
    }

    /// Where a line meant for the developer goes: stderr. The tests replace it.
    package static var note: (String) -> Void = { line in
        FileHandle.standardError.write(Data("⚠️ OllinVision: \(line)\n".utf8))
    }

    /// Whether the reason there are no frames is that permission was refused,
    /// at the prompt or before it, as against a camera that could not start.
    private(set) var isRefused = false

    /// Why there are no frames, in a sentence worth drawing, or `nil` while
    /// nothing has gone wrong. `start()` throws for what it can see itself;
    /// this carries what went wrong afterwards, once the permission prompt has
    /// returned and there is no caller left to throw to.
    public private(set) var unavailableReason: String?

    /// Stop capturing. Safe to call when not running. Called while the
    /// system's prompt is still up, it calls the start off: the answer, when
    /// it comes, opens nothing.
    public func stop() {
        switch phase {
        case .stopped:
            return
        case .asking:
            phase = .stopped
        case .running:
            session.stopRunning()
            phase = .stopped
        }
    }

    /// The latest captured frame as a drawable `Image`, or `nil` before the first
    /// frame arrives (or while permission is pending). A fresh image each new
    /// frame, so hold it only for the current `draw()`, never across frames.
    public var frame: Image? {
        guard let box = store.latest else { return nil }
        let id = ObjectIdentifier(box.cgImage)
        if cachedFrameID == id, let cachedImage { return cachedImage }
        let image = Image(cgImage: box.cgImage)
        cachedImage = image
        cachedFrameID = id
        return image
    }

    /// The pixel dimensions of the latest frame, or `nil` before one arrives.
    public var frameSize: Vector2? {
        guard let box = store.latest else { return nil }
        return Vector2(Double(box.width), Double(box.height))
    }

    /// The notice `drawFrame(camera)` shows before the first frame (`VideoFeed`;
    /// `fittedRectangle(in:)` comes from the same conformance).
    public var waitingMessage: String { "Waiting for camera…" }

    /// The step that opens the device, which the tests replace: a test must
    /// not turn a real camera on.
    package static var openDevice: @MainActor (Camera) throws -> Void = { try $0.openSession() }

    private func configureAndRun() throws {
        try Camera.openDevice(self)
        phase = .running
    }

    private func openSession() throws {
        if !configured {
            try configure()
            configured = true
        }
        // `startRunning()` is synchronous and can take a moment on first launch;
        // a one-time hitch at setup, acceptable for a sketch.
        session.startRunning()
    }

    private func configure() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        guard let captureDevice = Camera.resolveDevice(device) else {
            throw CameraError.noDevice
        }
        let input = try AVCaptureDeviceInput(device: captureDevice)
        guard session.canAddInput(input) else { throw CameraError.cannotAddInput }
        session.addInput(input)

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        let delegate = CameraCaptureDelegate(store: store, tapStore: tapStore)
        output.setSampleBufferDelegate(delegate, queue: queue)
        self.delegate = delegate
        guard session.canAddOutput(output) else { throw CameraError.cannotAddOutput }
        session.addOutput(output)
    }

    /// What choosing a camera reads off a device, so the choice can be tested
    /// without one.
    struct Candidate: Equatable {
        enum Kind: Equatable { case builtIn, continuity, external, deskView }
        var kind: Kind
        /// The virtual camera the Ollin Camera extension installs
        /// (`Apps/OllinCameraApp`): it shows what a sketch publishes, and a
        /// test card while nothing does.
        var isOllinCamera = false
    }

    /// Which of `candidates` a camera asking for `device` opens, given the
    /// index of the system's default device among them: the first of the
    /// asked kind, and the default's choice when none is connected. The
    /// default is the system's own, unless that is the Ollin Camera; then it
    /// is the built-in camera, or else the first device there is. The Ollin
    /// Camera is never chosen: a sketch reading it would show the test card,
    /// or its own frames.
    nonisolated static func choice(_ device: Device, among candidates: [Candidate],
                                   systemDefault: Int?) -> Int? {
        let usable = candidates.indices.filter { !candidates[$0].isOllinCamera }
        let fallback: Int? = {
            if let systemDefault, usable.contains(systemDefault) { return systemDefault }
            return usable.first { candidates[$0].kind == .builtIn } ?? usable.first
        }()
        let wanted: Candidate.Kind
        switch device {
        case .default:    return fallback
        case .builtIn:    wanted = .builtIn
        case .continuity: wanted = .continuity
        case .external:   wanted = .external
        case .deskView:   wanted = .deskView
        }
        return usable.first { candidates[$0].kind == wanted } ?? fallback
    }

    private static func resolveDevice(_ device: Device) -> AVCaptureDevice? {
        // The desk view is a camera a Mac makes out of a phone standing beside
        // it; a phone has no such camera of its own.
        #if os(macOS)
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .continuityCamera, .external, .deskViewCamera]
        #else
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .continuityCamera, .external]
        #endif
        var devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified).devices
        let system = AVCaptureDevice.default(for: .video)
        if let system, !devices.contains(system) { devices.append(system) }
        let candidates = devices.map {
            Candidate(deviceType: $0.deviceType, isContinuityCamera: $0.isContinuityCamera,
                      manufacturer: $0.manufacturer, modelID: $0.modelID)
        }
        let index = choice(device, among: candidates,
                           systemDefault: system.flatMap { devices.firstIndex(of: $0) })
        return index.map { devices[$0] }
    }
}

extension Camera.Candidate {
    /// A device read from what it says about itself. A nearby iPhone can
    /// report itself as an external camera that says it is a Continuity
    /// Camera, so that is asked too; the Ollin Camera is known by the maker
    /// and model its extension gives it (`OllinCameraProvider.swift`).
    init(deviceType: AVCaptureDevice.DeviceType, isContinuityCamera: Bool,
         manufacturer: String, modelID: String) {
        if deviceType == .continuityCamera || isContinuityCamera {
            kind = .continuity
        } else if deviceType == .builtInWideAngleCamera {
            kind = .builtIn
        } else {
            #if os(macOS)
            kind = deviceType == .deskViewCamera ? .deskView : .external
            #else
            kind = .external
            #endif
        }
        isOllinCamera = manufacturer == "Ollin" && modelID == "Ollin Camera"
    }
}

/// Why the camera couldn't start.
public enum CameraError: Error, Sendable {
    case noDevice
    case cannotAddInput
    case cannotAddOutput
}

/// Receives frames on the capture queue and fans them out: the display frame to
/// the `FrameStore`, and a copy to the installed frame tap for recognition.
///
/// Defined at file scope (not nested in the `@MainActor` `Camera`) on purpose, so
/// its delegate method stays **non-isolated**: the capture queue calls it off
/// the main thread, and a main-actor-isolated method would trip an executor
/// assertion the instant that happens. It captures only `Sendable` collaborators,
/// and its `CIContext` is touched only here on the serial capture queue.
private final class CameraCaptureDelegate: NSObject,
    AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {

    private let store: FrameStore
    private let tapStore: OSAllocatedUnfairLock<Held<FrameTap?>>
    private let context = CIContext()

    init(store: FrameStore, tapStore: OSAllocatedUnfairLock<Held<FrameTap?>>) {
        self.store = store
        self.tapStore = tapStore
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
        store.store(FrameBox(cgImage))
        if let tap = tapStore.withLock({ $0.value }) { tap(cgImage) }
    }
}

/// Holds the capture session and the app-termination observer so the camera can
/// stop the pipeline from the `@Sendable` `willTerminate` block and the nonisolated
/// `deinit`, both off the main actor. `AVCaptureSession.stopRunning()` is
/// documented safe to call from any thread, and the observer token is set once in
/// `init` and read once in `deinit`, so the unchecked `Sendable` is sound.
private final class Teardown: @unchecked Sendable {
    let session: AVCaptureSession
    var observer: (any NSObjectProtocol)?
    init(_ session: AVCaptureSession) { self.session = session }
    func stop() { session.stopRunning() }
    func dispose() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        session.stopRunning()
    }
}
