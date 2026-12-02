import Foundation
import CoreGraphics
import CoreVideo
import simd
import os
import Ollin
import OllinUSBMux
#if canImport(Darwin)
import Darwin
#endif

/// A live sensor stream from a tethered iPhone running the **Ollin** capture app
/// (Apps/OllinPhoneApp) — the phone runs ARKit on its own Neural Engine and streams
/// typed results the Mac reads in `draw()`: a 3D **body skeleton**, a **face** (the
/// deforming mesh + the 52 expression blendshapes), the **hands** in view (21-joint
/// skeletons, lifted to metric 3D on a LiDAR phone), the **text** it can read in
/// the scene (each line with its corners, lifted the same way), a world-facing
/// **RGBD depth frame** from the rear LiDAR, and **device motion**.
///
/// ```swift
/// let device = PhoneDevice()
/// override func setup() { device.start() }
/// override func draw() {
///     guard let body = device.latestBody else {
///         return drawStatus(device.waitingMessage, style: .info)
///     }
///     camera(.orbiting(target: body.center, radius: 2.5, azimuth: time * 0.3))
///     drawPointCloud(body.cloud())
/// }
/// ```
///
/// In **World** mode the capture app streams a world-facing RGBD frame from the
/// rear LiDAR instead: `latestFrame` / `pointCloud(...)` unproject it into a
/// colored cloud, and each frame's `latestPose` carries the 6DoF camera transform
/// for world fusion. The device is also a `FrameSource` + `VideoFeed`, so a vision
/// tracker can analyze the depth-mode color feed and `drawFrame` can letterbox it.
///
/// In **Room** mode the phone reconstructs the room as a triangle surface and sends
/// it block by block: `sceneMesh` is the room built up so far, ready to draw as one
/// `Mesh`, with every triangle labeled as a wall, the floor, a table, and so on.
/// The same mode reports the flat surfaces it finds, which is the short summary of
/// that room: `planes` holds a floor, a table top, or a wall as an outline to stand
/// something on or hang something from, and it needs no LiDAR.
///
/// In **Markers** mode the phone looks for pictures and scanned objects it has been
/// given, and reports each one it finds: `latestMarkers` carries a name, a placement
/// in the room, and the thing's real size, so a sketch stands on a printed picture.
///
/// In **Wand** mode the phone becomes a pointer rather than an observer:
/// `latestWand` carries where it is, which way it points, and what the thumb is
/// doing on the screen, so a sketch can be pointed at and pressed. It runs on plain
/// world tracking, so it needs no LiDAR.
///
/// In **Attention** mode the phone maps where its picture draws the eye:
/// `latestSaliency` carries a coarse heat map and the regions it peaks in,
/// `latestSaliencyHeatMap` the tintable glow, and `latestSaliencyFrame` the
/// camera frame they were read from.
///
/// In **Flow** mode the phone measures how its picture is moving: `latestFlow`
/// is a dense field of motion vectors between two consecutive frames, read the
/// way the Mac's own optical-flow tracker is read (`vector(at:in:)`,
/// `samples(in:every:)`, `averageFlow(in:)`, over the same `MotionField`), and
/// `latestFlowFrame` is the camera frame it was measured on.
///
/// In **Touch** mode the phone stops watching altogether and becomes something
/// you play: the whole screen is a control surface, and `touches` carries every
/// finger on the glass (`down`) beside every finger that landed since you last
/// looked (`taps()`). No camera runs, so the phone stays cool.
///
/// `latestLight` says how bright and how warm the room is. It arrives in every
/// mode that runs an ARKit session, which is all of them but Selfie, Touch, and
/// Sketch, so a sketch can match the light it is standing in.
///
/// `latestAir` is the barometer: how hard the air presses, and how far the phone
/// has risen since it started measuring. It needs no camera either, so it arrives
/// beside whichever mode is running, once the app's **Air** switch is on.
///
/// `sounds` is what the phone's microphone hears, named: the same level and
/// trigger reads the Mac's own sound classifier gives, so a clap or a bark in the
/// room can drive the sketch. It needs no camera, so it arrives beside whichever
/// mode is running, once the app's **Hear** switch is on.
///
/// Traffic runs the other way too, and it is the only thing that does. `use(_:)`
/// asks the phone for a mode and `look(for:)` hands it the pictures to look for,
/// so the sketch carries its own references instead of leaving them in a folder on
/// one particular phone. Both are remembered and said again on every connect.
/// `latestState` is what the phone answers: where it landed, and what it could not
/// use.
///
/// `latestCamera` is where the phone's camera stood and what its lens was, for
/// the frame the rest belongs to. It arrives in every mode that runs an ARKit
/// session, and it is what a sketch draws in the room through: `camera(view)`
/// sets a 3D camera that matches the phone's. Its `picture` is the camera's own
/// picture of that frame, sent up the cable as video once a sketch reads it,
/// so `drawPhonePicture(view)` puts the room behind whatever is drawn in it.
///
/// Launch the Ollin capture app on the iPhone and connect the cable; the device
/// keeps retrying, so plugging in or starting the app mid-run just works. The
/// transport is the standard `usbmuxd` tunnel (port 1338); the wire format is
/// Ollin's own (`PhoneWire`).
///
/// The same device plays a **recording** the capture app made with no cable at
/// all: `PhoneDevice(playing:)` takes a `PhoneRecording`, and everything above
/// reads the same, at the frame it was sensed on, with the camera's own
/// picture beside it.
@MainActor
public final class PhoneDevice: FrameSource, VideoFeed {

    /// The TCP port the Ollin capture app listens on (tunnelled via usbmuxd) —
    /// defined once in `PhoneWire` so both ends agree.
    public nonisolated static let streamPort: UInt16 = PhoneWire.streamPort

    let reader: PhoneStreamReader

    /// What the phone hears, named: every label its sound classifier reports
    /// with how sure it is, the strongest one, and the sounds that just started.
    /// The phone listens only while its **Hear** switch is on; `isListening`
    /// says whether readings are arriving.
    public let sounds = PhoneSounds()

    /// The phone's screen as a control surface: every finger on the glass, and
    /// every finger that landed since you last looked. Populated in **Touch**
    /// mode, which runs no camera at all.
    public let touches = PhoneTouches()

    /// What the faces in view are doing, as things that happen: the moment a
    /// blink, a smile, or an open mouth begins. Fed in **Face** mode, from the
    /// cable or a recording.
    public let expressions = PhoneExpressions()

    // Build the drawable `RGBDFrame` lazily and cache it by the box's sequence, so
    // repeated reads in one `draw()` (frame, frameSize, pointCloud) reuse it.
    private var cachedSequence: Int?
    private var cachedFrame: RGBDFrame?

    // The segmentation matte and cutout are built lazily and cached independently by
    // sequence — so a sketch reading only the matte never pays to build the cutout
    // (the accessor itself is the arm; building runs here on the main actor, not on
    // the reader thread, so an unread surface is never produced).
    private var cachedSegMatteSequence: Int?
    private var cachedSegMatte: Image?
    private var cachedSegCutoutSequence: Int?
    private var cachedSegCutout: Image?

    // The attention heat map and its color frame, cached the same way: a sketch
    // reading only the regions or the salience query never builds either image.
    private var cachedSaliencyHeatSequence: Int?
    private var cachedSaliencyHeat: Image?
    private var cachedSaliencyFrameSequence: Int?
    private var cachedSaliencyFrame: Image?

    // The flow reading's color frame, cached the same way: a sketch reading
    // only the field never stands the picture up.
    private var cachedFlowFrameSequence: Int?
    private var cachedFlowFrame: Image?

    /// The recording this device plays, or `nil` for a device on the cable.
    /// Pause it, seek it, set how loud its sound is, and read any of its
    /// frames through this.
    public let recording: PhoneRecording?

    /// While `true`, the recording's sound is held silent: the transport is
    /// replaying frames that should pass unheard.
    package var transportMuted = false

    // What a recording has handed over so far: whether the device is taking
    // its records at all, the frame it last took, and the last record of it.
    private var isFeeding = false
    private var fedFrame: Int?
    private var fedThrough = -1

    /// The camera's picture off the cable, on a connection of its own that
    /// opens only while a sketch reads the picture. `nil` for a device that
    /// plays a recording, whose picture is the recording's video.
    let cameraFeed: PhoneCameraFeed?
    private let cameraTextures = PhonePictureTextures()
    /// The newest picture as an image, kept by the frame it was made from, so
    /// two reads in one `draw()` wrap one texture.
    private var cachedCameraPicture: (number: Int, image: Image)?
    private var isStarted = false
    /// Whether `start()` opens the sensor connection. False for a test that
    /// feeds the device itself and must not find a phone on the desk, and for
    /// a device that reads the phone it runs on.
    private let dialsCable: Bool

    /// The phone's own sensors, when the sketch runs on the phone: the readers
    /// hand their readings and the camera's frames over inside this process.
    /// `nil` for a device on the cable and for one that plays a recording.
    let ownSensors: PhoneOwnSensors?

    /// Create a device that reads the phone.
    ///
    /// On a Mac that is the phone on the cable, running the capture app, on
    /// its stream port. In a sketch that runs on a phone or a tablet it is
    /// that device's own sensors, with no capture app and no cable, and `port`
    /// means nothing: the sketch asks for what it wants read with `use(_:)`.
    /// `readsOwnSensors` says which of the two this is.
    public init(port: UInt16 = PhoneDevice.streamPort) {
        recording = nil
        let reader = PhoneStreamReader(port: port, sounds: sounds, touches: touches,
                                       expressions: expressions)
        self.reader = reader
        #if os(iOS) && !targetEnvironment(macCatalyst)
        dialsCable = false
        cameraFeed = nil
        let sensors = PhoneOwnSensors(reader: reader)
        sensors.driver = PhoneSensorHub(feeding: sensors)
        ownSensors = sensors
        #else
        dialsCable = true
        cameraFeed = PhoneCameraFeed(onPictureTime: Self.pictureClock(of: reader))
        ownSensors = nil
        #endif
    }

    /// A device for a test that stands in for the phone's own sensors: `driver`
    /// starts nothing, and the test hands frames and readings to `ownSensors`
    /// the way the readers do.
    init(sensing driver: PhoneSensorDriver) {
        recording = nil
        dialsCable = false
        let reader = PhoneStreamReader(port: PhoneDevice.streamPort, sounds: sounds, touches: touches,
                                       expressions: expressions)
        self.reader = reader
        cameraFeed = nil
        let sensors = PhoneOwnSensors(reader: reader)
        sensors.driver = driver
        ownSensors = sensors
    }

    /// A device for a test that stands in for the phone: its sensor connection
    /// is never opened (the test hands messages to `reader`), and its camera
    /// connection is opened by `connect`, one end of a socket pair.
    init(cameraConnect connect: @escaping @Sendable (UInt16) throws -> Int32,
         pictureWantedFor wantedFor: TimeInterval = PhoneCameraFeed.wantedFor) {
        recording = nil
        dialsCable = false
        let reader = PhoneStreamReader(port: PhoneDevice.streamPort, sounds: sounds, touches: touches,
                                       expressions: expressions)
        self.reader = reader
        cameraFeed = PhoneCameraFeed(wantedFor: wantedFor, onPictureTime: Self.pictureClock(of: reader),
                                     connect: connect)
        ownSensors = nil
    }

    /// Create a device that plays a recording in place of a phone on the cable.
    ///
    /// Keep the device in a property of the sketch: the sketch hands its clock
    /// to what it holds, and that clock is what moves the recording. It
    /// advances with the sketch's `time`, so it holds while the sketch is
    /// paused, and an export lands on the same frames in every run.
    public init(playing recording: PhoneRecording) {
        self.recording = recording
        dialsCable = false
        reader = PhoneStreamReader(port: PhoneDevice.streamPort, sounds: sounds, touches: touches,
                                       expressions: expressions)
        cameraFeed = nil
        ownSensors = nil
    }

    deinit { cameraFeed?.stop() }

    /// What the camera feed calls as each picture becomes the newest, built
    /// outside the main actor so the decoder's thread carries no executor
    /// assertion into it.
    nonisolated private static func pictureClock(of reader: PhoneStreamReader)
        -> @Sendable (Double?) -> Void {
        { time in reader.pictureArrived(at: time) }
    }

    /// Begin connecting and streaming. Safe to call once; the reader retries on its
    /// own until the phone is attached and the app is serving. A device that
    /// plays a recording begins handing its frames over. A device that reads
    /// the phone it runs on starts that phone's motion and the mode asked for
    /// with `use(_:)`, and no camera before a mode is asked for.
    public func start() {
        guard recording == nil else {
            isFeeding = true
            return
        }
        isStarted = true
        if let ownSensors { return ownSensors.start() }
        if dialsCable { reader.start() }
    }

    /// Stop streaming and close the connection. Safe to call when not started.
    /// A device that plays a recording stops taking its frames; what it last
    /// read stays readable.
    public func stop() {
        guard let recording else {
            isStarted = false
            ownSensors?.stop()
            reader.stop()
            cameraFeed?.stop()
            cachedCameraPicture = nil
            return
        }
        isFeeding = false
        recording.quietSound()
    }

    /// Whether sensor frames are currently arriving, from the phone or from the
    /// recording.
    public var isRunning: Bool {
        if let ownSensors { return ownSensors.isDelivering() }
        return recording == nil ? reader.isConnected : (isFeeding && fedFrame != nil)
    }

    /// Whether the feed shows the world as it happens (`VideoFeed`): `true`
    /// while the phone's frames arrive, over the cable or from the sensors of
    /// the phone the sketch runs on, and `false` for a device that plays a
    /// recording.
    public var isLive: Bool {
        if let ownSensors { return ownSensors.isDelivering() }
        return recording == nil && reader.isConnected
    }

    /// Whether this device reads the sensors of the phone or tablet the sketch
    /// is running on, in place of a phone on the cable. Always `false` on a
    /// Mac and for a device that plays a recording.
    ///
    /// Such a device runs the mode the sketch asks for with `use(_:)`. It is
    /// live while the sensors report anything at all, the phone's motion
    /// included, so being live does not say the mode is running: `latestState`
    /// is where a sketch learns that the hardware cannot run what it asked
    /// for, and `waitingMessage` says so in a sentence. Where nothing reports
    /// at all it is never live, and a sketch that keeps a recording beside it
    /// plays that.
    public var readsOwnSensors: Bool { ownSensors != nil }

    // MARK: - The camera (every mode that runs an ARKit session)

    /// Where the phone's camera stood on the latest frame, and what its lens
    /// was, or `nil` before one arrives. Upright for how the phone was held.
    ///
    /// It carries the frame's picture too, so `drawPhonePicture(_:)` and
    /// `camera(_:)` put a sketch in the room the phone sees. A recording
    /// always has the picture. On the cable the phone sends it as video once
    /// a sketch reads `picture`, and stops when nothing has read it for two
    /// seconds, so a sketch that wants only where the camera stood costs the
    /// phone no video.
    ///
    /// **While the picture is arriving, this is the picture's own frame**: the
    /// newest picture decoded, with where the camera stood when it was taken,
    /// which is what keeps a thing drawn in the room on its place in the
    /// picture while the phone moves. That frame is a few behind the newest
    /// one the phone has sensed, by the time the video takes to cross. With no
    /// picture arriving it is the newest frame sensed, and its `picture` is
    /// `nil`.
    public var latestCamera: PhoneCamera? {
        if let recording {
            guard let sample = reader.latestCamera, let fedFrame else {
                return reader.latestCamera.map {
                    var camera = PhoneCamera($0)
                    camera.isMirrored = recording.isMirrored
                    return camera
                }
            }
            return recording.camera(for: sample, frame: fedFrame)
        }
        // The phone's own camera: the newest frame as delivered, with its
        // picture stood upright when it is read. With no session running (it
        // was stopped) it is the last record taken, without a picture.
        if let ownSensors {
            let mirrored = ownSensors.mode?.isMirrored ?? false
            guard let frame = ownSensors.newest else {
                return reader.latestCamera.map {
                    var camera = PhoneCamera($0)
                    camera.isMirrored = mirrored
                    return camera
                }
            }
            var camera = PhoneCamera(frame.sample)
            camera.isMirrored = mirrored
            camera.pictureSource = { [weak ownSensors] in ownSensors?.picture(of: frame) }
            return camera
        }
        // On the cable the phone says which mode it is in, and the mode says
        // whether its picture is a mirror.
        let mirrored = reader.latestState?.mode.isMirrored ?? false
        if let frame = cameraFeed?.latest {
            var camera = PhoneCamera(frame.sample)
            camera.isMirrored = mirrored
            // The lens is brought to the picture's own size, should the two differ.
            let w = CVPixelBufferGetWidth(frame.buffer), h = CVPixelBufferGetHeight(frame.buffer)
            if camera.intrinsics.width != w || camera.intrinsics.height != h {
                camera.intrinsics = camera.intrinsics.scaled(toWidth: w, height: h)
            }
            camera.pictureSource = { [weak self] in self?.cameraPicture(of: frame) }
            return camera
        }
        guard let sample = reader.latestCamera else { return nil }
        var camera = PhoneCamera(sample)
        camera.isMirrored = mirrored
        // Reading the picture is the asking: the first read opens the camera
        // connection, and the picture is there a few frames later.
        camera.pictureSource = { [weak self] in
            self?.wantCameraPicture()
            return nil
        }
        return camera
    }

    /// Say that the sketch is reading the camera's picture, which is what
    /// keeps the phone sending it.
    private func wantCameraPicture() {
        guard isStarted else { return }
        cameraFeed?.keepWanted()
    }

    /// One decoded frame as an image, wrapped once however often it is read.
    private func cameraPicture(of frame: PhoneCameraFeed.Frame) -> Image? {
        wantCameraPicture()
        if let cached = cachedCameraPicture, cached.number == frame.number { return cached.image }
        guard let image = cameraTextures.image(from: frame.buffer) else { return nil }
        cachedCameraPicture = (frame.number, image)
        return image
    }

    /// The last thing that went wrong with the camera's picture on the cable,
    /// as a sentence worth drawing, or `nil`. It is cleared when a picture
    /// decodes again. A `picture` that is `nil` with no error here has not
    /// arrived yet, which is not a failure. A device that plays a recording
    /// reports through `recording.lastError`. A device that reads the phone it
    /// runs on reports why the running mode's camera session failed, until a
    /// frame arrives again.
    public var lastError: String? { ownSensors?.lastError ?? cameraFeed?.lastError }

    /// Every body the phone is tracking, newest set each frame, empty before any
    /// arrive or when nobody is in view. ARKit follows one body today; the list
    /// keeps the surface ready if that grows. Populated in **Body** mode (rear
    /// camera).
    public var latestBodies: [PhoneBody] { reader.latestPoses.map(PhoneBody.init) }

    /// The tracked body, the first of `latestBodies`, or `nil` when nobody is in
    /// view. A fresh value each time the phone sends a pose; read it within the
    /// current `draw()`.
    public var latestBody: PhoneBody? { latestBodies.first }

    /// Every face the phone is tracking — each with mesh, blendshapes, and head pose
    /// — newest set each frame, empty before any arrive or when no face is in view.
    /// The front TrueDepth camera tracks up to 3 faces at once. Populated in **Face**
    /// mode (front camera); body and face are mutually exclusive, so only one of
    /// `latestBody`/`latestFaces` updates at a time.
    public var latestFaces: [PhoneFace] { reader.latestFaces.map(PhoneFace.init) }

    /// The most prominent tracked face — the first of `latestFaces` — or `nil` when
    /// none is in view. The convenience for the common single-person case; read
    /// `latestFaces` to handle several people at once.
    public var latestFace: PhoneFace? { latestFaces.first }

    /// Every hand the phone currently sees (up to 4), newest set each frame, empty
    /// before any arrive or when no hand is in view. Populated in **Hands** mode
    /// (rear camera): each is a 21-joint skeleton with upright 2D image points,
    /// and on a LiDAR phone each joint also carries a metric 3D position in ARKit
    /// world space, lifted through the depth map and the camera pose.
    public var latestHands: [PhoneHand] { reader.latestHands.map(PhoneHand.init) }

    /// The most confident hand in view, or `nil` when none is: the convenience for
    /// the common one-hand case; read `latestHands` to handle several at once.
    public var latestHand: PhoneHand? {
        latestHands.max { $0.confidence < $1.confidence }
    }

    /// Every line of text the phone can currently read, newest set each frame,
    /// empty before any arrive or when none is in view. Populated in **Text** mode
    /// (rear camera): each line carries what it says, the reader's confidence, and
    /// its four corners as upright 2D image points; on a LiDAR phone the corners
    /// also lift to metric 3D in ARKit world space, so a sign stands where it
    /// hangs in the room.
    public var latestTexts: [PhoneText] { reader.latestTexts.map(PhoneText.init) }

    /// The line filling the most of the picture, or `nil` when none is in view:
    /// the convenience for the common one-sign case (a frame of readable text is
    /// usually one big line and several small ones). Read `latestTexts` for all
    /// of them.
    public var latestText: PhoneText? {
        latestTexts.max { $0.imageArea < $1.imageArea }
    }

    /// Every picture and object the phone knows and can currently see, newest set
    /// each frame, empty before any arrive or when none is in view. Populated in
    /// **Markers** mode (rear camera): the phone holds a library of reference
    /// pictures and scanned objects, and reports each one it finds as a named 6DoF
    /// placement in ARKit world space with the thing's real size in meters.
    ///
    /// A picture that has left the view stays in the list with `isTracked` off,
    /// holding its last placement, so a sketch decides whether to keep drawing on it.
    public var latestMarkers: [PhoneMarker] { reader.latestMarkers.map(PhoneMarker.init) }

    /// The marker with this name, or `nil` when the phone is not seeing it. The
    /// name is the reference file's own name without its extension or its stated
    /// size, so `poster@30cm.png` on the phone is `device.marker(named: "poster")`.
    /// A marker being followed wins over one that has left the view.
    public func marker(named name: String) -> PhoneMarker? {
        let matches = latestMarkers.filter { $0.name == name }
        return matches.first(where: \.isTracked) ?? matches.first
    }

    /// The biggest marker the phone is following, or `nil` when it is following
    /// none: the convenience for the common one-picture case. Read `latestMarkers`
    /// to handle several at once.
    public var latestMarker: PhoneMarker? {
        let followed = latestMarkers.filter(\.isTracked)
        return followed.max { a, b in a.width * a.height < b.width * b.height }
    }

    /// The phone held as a pointer, or `nil` before a reading arrives. Populated in
    /// **Wand** mode (rear camera, plain world tracking, so it needs no LiDAR).
    ///
    /// It carries where the phone is, which way it points, and what the thumb is
    /// doing on the screen. `ray` runs out of the back of the phone, so a sketch
    /// asks it what the person is pointing at.
    public var latestWand: PhoneWand? { reader.latestWand.map(PhoneWand.init) }

    /// The latest CoreMotion sample, or `nil` before one arrives — the cheap
    /// transport smoke-test (it moves the moment the wire is alive, before ARKit
    /// has found a body).
    public var latestMotion: PhoneMotion? { reader.latestMotion.map(PhoneMotion.init) }

    // MARK: - World mode (rear LiDAR RGBD)

    /// The latest world-facing RGBD frame, or `nil` before one arrives. Populated
    /// when the capture app is in **World** mode (rear LiDAR); body/face modes don't
    /// produce depth. A fresh frame each time the phone sends one — read it within
    /// the current `draw()`.
    public var latestFrame: RGBDFrame? {
        guard let box = reader.latestDepth else { return nil }
        if cachedSequence == box.sequence, let cachedFrame { return cachedFrame }
        // A frame off the cable brings its own small picture. One out of a
        // recording takes the matching frame of the video, as the sensor
        // delivered it, since that is the frame the depth map lines up with.
        let color: Image
        if let own = box.color {
            color = Image(cgImage: own)
        } else if let recording, let index = recording.frame(atCaptureTime: box.timestamp),
                  let picture = recording.sensorPicture(at: index) {
            color = picture
        } else {
            return nil
        }
        let frame = RGBDFrame(color: color, depth: box.depth,
                              confidence: box.confidence, depthWidth: box.depthWidth,
                              depthHeight: box.depthHeight, intrinsics: box.intrinsics)
        cachedSequence = box.sequence
        cachedFrame = frame
        return frame
    }

    /// Unproject the latest depth frame into a `PointCloud` (see `RGBDFrame.pointCloud`
    /// for the parameters). `nil` until the first World-mode frame arrives. The rear
    /// LiDAR reaches across a room, so the defaults open the depth range up.
    public func pointCloud(minConfidence: DepthConfidence = .medium,
                           depthRange: ClosedRange<Double>? = nil,
                           step: Int = 1,
                           pointSize: Double = 0.009) -> PointCloud? {
        latestFrame?.pointCloud(minConfidence: minConfidence, depthRange: depthRange,
                                     step: step, pointSize: pointSize)
    }

    /// The 6DoF camera pose of the latest World-mode frame (ARKit's camera→world
    /// `simd_float4x4`), or `nil` before one arrives. ARKit's world is fixed and
    /// gravity-aligned, so transforming a frame's camera-space cloud by this pose
    /// places it where it really is in the room — feed both to a `WorldCloud` to
    /// fuse a sweep of frames into one scene (see `PointCloud.transformed(by:)`).
    public var latestPose: simd_float4x4? { reader.latestPose3D }

    /// An identifier that changes whenever a new World-mode depth frame arrives —
    /// the frame's stream sequence number. `draw()` runs faster than depth frames
    /// stream in, so a fusion sketch compares this against the last value it fused
    /// to add each frame exactly once. `nil` before the first frame.
    public var latestFrameVersion: Int? { reader.latestDepth?.sequence }

    // MARK: - Segment and Selfie modes (person segmentation)

    /// The latest person-segmentation matte as a tintable white-alpha `Image`, or
    /// `nil` before one arrives. Populated when the capture app is in **Segment**
    /// mode (rear camera, ARKit's on-device person segmentation) or **Selfie** mode
    /// (front camera, a Vision pass; the feed arrives mirrored, like the phone's own
    /// front-camera preview). Drawn as-is it's a
    /// white silhouette; `tint(_:)` recolors it into a shadow, glow, or solid fill.
    /// Draw it into the same rectangle as the color feed and it lines up.
    public var latestSegmentationMatte: Image? {
        guard let box = reader.latestSegmentation else { return nil }
        if cachedSegMatteSequence == box.sequence, let cachedSegMatte { return cachedSegMatte }
        let matte = SegmentationImages.matteImage(from: box.matte)
        cachedSegMatteSequence = box.sequence
        cachedSegMatte = matte
        return matte
    }

    /// The latest person **cutout**, the camera frame's pixels where the matte is on
    /// and transparent elsewhere, or `nil` before a Segment- or Selfie-mode frame
    /// arrives.
    /// The person lifted off the background, ready to composite over anything you
    /// draw. Costs a little more than the matte (the color is masked), so it's built
    /// only when read.
    public var latestSegmentationCutout: Image? {
        guard let box = reader.latestSegmentation else { return nil }
        if cachedSegCutoutSequence == box.sequence, let cachedSegCutout { return cachedSegCutout }
        // Rotate the full-resolution color upright only now, when the cutout is
        // actually read (the matte was rotated upright at decode time); both use the
        // same quarter-turn count, so they stay aligned.
        let color = rotatedCGImage(box.color, quarterTurnsCW: box.orientation) ?? box.color
        let cutout = SegmentationImages.cutoutImage(frame: color, matte: box.matte)
        cachedSegCutoutSequence = box.sequence
        cachedSegCutout = cutout
        return cutout
    }

    // MARK: - Attention mode (where the picture draws the eye)

    /// The latest reading of where the phone's picture draws the eye, or `nil`
    /// before one arrives. Populated in **Attention** mode (rear camera): the
    /// phone runs the attention model on its own Neural Engine and streams the
    /// coarse heat map plus the regions it peaks in. `salience(at:in:)` reads the
    /// value under any canvas point; on a LiDAR phone each region's center also
    /// stands in ARKit world space.
    public var latestSaliency: PhoneSaliency? {
        reader.latestSaliency.map { PhoneSaliency($0.sample) }
    }

    /// The latest attention heat map as a tintable white-alpha `Image`, or `nil`
    /// before an Attention-mode reading arrives. Drawn as-is it is a white glow
    /// where the eye goes; `tint(_:)` recolors it into a spotlight, a fog, a
    /// warm haze. Draw it into the same rectangle as `latestSaliencyFrame` and
    /// it lines up. Coarse on purpose (the model's own resolution): stretching
    /// it over the frame is how it is meant to be used.
    public var latestSaliencyHeatMap: Image? {
        guard let box = reader.latestSaliency else { return nil }
        if cachedSaliencyHeatSequence == box.sequence, let cachedSaliencyHeat {
            return cachedSaliencyHeat
        }
        let sample = box.sample
        guard let gray = SegmentationImages.grayCGImage(fromPlane: sample.heat,
                                                        width: sample.heatWidth,
                                                        height: sample.heatHeight),
              let heat = SegmentationImages.matteImage(from: gray) else { return nil }
        cachedSaliencyHeatSequence = box.sequence
        cachedSaliencyHeat = heat
        return heat
    }

    /// The camera frame the latest attention reading was made from, upright for
    /// how the phone was held, or `nil` before one arrives. The backdrop to draw
    /// the heat map and the region boxes over; built only when read.
    public var latestSaliencyFrame: Image? {
        guard let box = reader.latestSaliency, let color = box.color else { return nil }
        if cachedSaliencyFrameSequence == box.sequence, let cachedSaliencyFrame {
            return cachedSaliencyFrame
        }
        let upright = rotatedCGImage(color, quarterTurnsCW: Int(box.sample.orientation)) ?? color
        let frame = Image(cgImage: upright)
        cachedSaliencyFrameSequence = box.sequence
        cachedSaliencyFrame = frame
        return frame
    }

    // MARK: - Flow mode (how the picture is moving)

    /// The latest reading of how the phone's picture is moving, or `nil` before
    /// one arrives. Populated in **Flow** mode (rear camera): the phone measures
    /// optical flow between consecutive camera frames and streams the field,
    /// which reads the way the Mac's own tracker's field does: `vector(at:in:)`
    /// under a canvas point, `samples(in:every:)` as a grid of arrows,
    /// `averageFlow(in:)` as the global drift; `field` is the same `MotionField`
    /// value. `interval` is the time between the two frames measured, so a
    /// vector over it is a speed. Needs no LiDAR.
    public var latestFlow: PhoneFlow? { reader.latestFlow?.reading }

    /// The camera frame the latest flow reading was measured on, upright for
    /// how the phone was held, or `nil` before one arrives. Draw the field into
    /// the same rectangle and the arrows land on what moved; built only when
    /// read.
    public var latestFlowFrame: Image? {
        guard let box = reader.latestFlow, let color = box.color else { return nil }
        if cachedFlowFrameSequence == box.sequence, let cachedFlowFrame {
            return cachedFlowFrame
        }
        let upright = rotatedCGImage(color, quarterTurnsCW: Int(box.orientation)) ?? color
        let frame = Image(cgImage: upright)
        cachedFlowFrameSequence = box.sequence
        cachedFlowFrame = frame
        return frame
    }

    // MARK: - Room mode (the reconstructed room surface)

    /// The room the phone has reconstructed so far, as a growing set of triangle
    /// blocks. Populated when the capture app is in **Room** mode (rear LiDAR): the
    /// phone builds a real surface of the space on its own Neural Engine and streams
    /// it block by block, sharpening as you walk around.
    ///
    /// Building its combined `mesh` walks the whole room, so gate the rebuild on
    /// `sceneMeshVersion` instead of doing it every frame.
    public var sceneMesh: PhoneSceneMesh { reader.sceneMesh }

    /// A number that changes whenever a block of the room arrives or is retired.
    /// The room mesh is large and `draw()` runs far faster than blocks stream in, so
    /// compare this against the last value you built from and rebuild only when it
    /// moves. `nil` before the first block arrives.
    public var sceneMeshVersion: Int? { reader.sceneMeshVersion }

    /// Forget the scanned room and start collecting it again. The phone keeps its
    /// own reconstruction, so blocks return as it re-reports them; this clears what
    /// the Mac is holding, which is what a sketch wants when it starts a new scan.
    public func resetSceneMesh() { reader.resetSceneMesh() }

    /// The flat surfaces the phone has found so far: a floor, a table top, a wall,
    /// each as a labeled outline placed in the room. Populated in **Room** mode
    /// beside the reconstructed surface, and unlike that surface it needs no LiDAR,
    /// so it fills in on any phone that runs the capture app.
    ///
    /// A surface grows as the phone sees more of it, so read it fresh each frame
    /// rather than holding on to one.
    public var planes: PhonePlanes { reader.planes }

    /// A number that changes whenever a surface arrives, grows, or is retired.
    /// Compare it against the last value you built from to rebuild only on a change.
    /// `nil` before the first surface arrives.
    public var planesVersion: Int? { reader.planesVersion }

    /// Forget the flat surfaces found so far and start collecting them again. The
    /// phone keeps its own, so they return as it re-reports them.
    public func resetPlanes() { reader.resetPlanes() }

    // MARK: - A surface to draw on

    /// The flat surface under a point of the canvas, for a canvas of `size`
    /// that the camera's picture covers: the surface under a click.
    ///
    /// Where the phone found surfaces (Room mode), it is the nearest one the
    /// line of sight through the point meets. Where it found none there and
    /// the frame carries depth (World mode), the surface is fitted from the
    /// depth under the point: started there and grown over every sample that
    /// lies on the same plane (`RGBDFrame.surface(atColumn:row:pose:tolerance:minConfidence:)`,
    /// which says what `tolerance` is). So a World-mode recording, which
    /// carries no surface of its own, can still be drawn on.
    ///
    /// ```swift
    /// override func mousePressed() {
    ///     if let clicked = device.surface(under: mouse, covering: Vector2(width, height)) {
    ///         wall = clicked          // kept in the sketch from here on
    ///     }
    /// }
    /// ```
    ///
    /// A fitted surface is one frame's reading. Keep the one you were handed
    /// in a property of the sketch, and it stays put; ask again on every frame
    /// and it trembles with the depth's noise. Returns `nil` when there is no
    /// camera yet, or neither a found surface nor a flat stretch of depth
    /// under the point.
    public func surface(under canvasPoint: Vector2, covering size: Vector2,
                        tolerance: Double = 0.02) -> PhonePlane? {
        guard let view = latestCamera else { return nil }
        let ray = view.ray(through: canvasPoint, covering: size)
        if let found = planes.nearest(along: ray) { return found }
        return fittedSurface(toward: ray.direction, expecting: nil, tolerance: tolerance)
    }

    /// The flat surface a point of the room lies on: the found surface it is
    /// on (within five centimeters), or failing that one fitted from the
    /// frame's depth around the point, as `surface(under:covering:tolerance:)`
    /// fits one.
    ///
    /// A point of the room is the way to name a surface that lasts: it does
    /// not depend on the frame or on where the camera stood, so it can sit in
    /// a `@Param` and choose the same wall in every run.
    ///
    /// Returns `nil` when no found surface passes through the point and the
    /// depth cannot place one there: the point is out of the camera's view on
    /// this frame, something stands in front of it, or what is there is not
    /// flat.
    public func surface(at point: Vector3, tolerance: Double = 0.02) -> PhonePlane? {
        if let found = planes.nearest(to: point), found.distance(to: point) <= 0.05 { return found }
        guard let box = reader.latestDepth else { return nil }
        let eye = box.transform.columns.3
        let toward = point - Vector3(Double(eye.x), Double(eye.y), Double(eye.z))
        guard toward.lengthSquared > 1e-12 else { return nil }
        return fittedSurface(toward: toward, expecting: point, tolerance: tolerance)
    }

    /// The surface fitted from the newest depth frame along a direction from
    /// that frame's camera. With `expecting`, the depth measured there has to
    /// agree with that point and the surface has to pass through it.
    private func fittedSurface(toward direction: Vector3, expecting point: Vector3?,
                               tolerance: Double) -> PhonePlane? {
        guard let box = reader.latestDepth else { return nil }
        // The direction in the depth camera's own axes: x right, y up, -z ahead.
        let pose = box.transform
        func along(_ axis: SIMD4<Float>, _ v: Vector3) -> Double {
            v.x * Double(axis.x) + v.y * Double(axis.y) + v.z * Double(axis.z)
        }
        let x = along(pose.columns.0, direction), y = along(pose.columns.1, direction)
        let ahead = -along(pose.columns.2, direction)
        guard ahead > 1e-9 else { return nil }
        let lens = box.intrinsics
        let column = lens.cx + lens.fx * x / ahead
        let row = lens.cy - lens.fy * y / ahead
        guard column >= -0.5, column <= Double(box.depthWidth) - 0.5,
              row >= -0.5, row <= Double(box.depthHeight) - 0.5,
              box.depth.count >= box.depthWidth * box.depthHeight else { return nil }

        if let point {
            // The depth there has to be the point's own, or the point is
            // behind whatever the camera really saw.
            let eye = pose.columns.3
            let offset = point - Vector3(Double(eye.x), Double(eye.y), Double(eye.z))
            let expected = -along(pose.columns.2, offset)
            let index = min(box.depthHeight - 1, max(0, Int(row.rounded()))) * box.depthWidth
                + min(box.depthWidth - 1, max(0, Int(column.rounded())))
            let measured = Double(box.depth[index])
            guard measured > 0, measured.isFinite,
                  abs(measured - expected) <= max(0.05, 0.03 * expected) else { return nil }
        }
        guard let found = DepthSurface.grown(
            depth: box.depth, confidence: box.confidence, width: box.depthWidth, height: box.depthHeight,
            intrinsics: lens, column: column, row: row, pose: pose, tolerance: tolerance,
            minConfidence: .medium) else { return nil }
        if let point, abs(found.plane.distance(to: point)) > max(0.05, 2 * tolerance) { return nil }
        return PhonePlane(fitted: found)
    }

    // MARK: - The room's light (every mode)

    /// How bright and how warm the room is, or `nil` before the first reading. The
    /// phone measures this from its camera image in **every** mode, a few times a
    /// second, so a sketch can light itself the way the room is lit.
    ///
    /// In **Face** mode it also carries the direction the strongest light comes
    /// from, which ARKit reads off the face itself.
    public var latestLight: PhoneLight? { reader.latestLight.map(PhoneLight.init) }

    // MARK: - The air around it (every mode)

    /// What the phone's barometer reads, or `nil` before the first reading: how
    /// hard the air presses, and how far the phone has risen since it started
    /// measuring. It needs no camera, so it arrives beside whichever mode is
    /// running, once the capture app's **Air** switch is on.
    public var latestAir: PhoneAir? { reader.latestAir.map(PhoneAir.init) }

    // MARK: - Asking the phone (the Mac-to-phone direction)

    /// Ask the phone to run a mode, so the sketch does not need somebody to tap it.
    ///
    /// Call it in `setup()` beside `start()`. The ask is remembered rather than
    /// fired once, so it is said again every time the phone connects: plugging the
    /// cable in, or launching the capture app, after the sketch started is the same
    /// as having done it first.
    ///
    /// The person keeps the last word. A tap on the phone's own screen moves it,
    /// and nothing here moves it back, which is what lets somebody take over a
    /// running piece. `latestState` is how the sketch learns where it ended up.
    ///
    /// A device that reads the phone it runs on has nobody to tap it, so this
    /// is the one way a mode begins there. Each mode is a camera session of
    /// its own, and a new one starts the room over from where the phone is.
    public func use(_ mode: PhoneCaptureMode) {
        if let ownSensors { return ownSensors.use(mode) }
        reader.declare(mode: mode)
    }

    /// Whether the sketch has asked the phone for a mode.
    var hasAskedForMode: Bool { ownSensors?.hasAskedForMode ?? (reader.declaredMode != nil) }

    /// Tell the phone what to look for in **Markers** mode: the pictures and the
    /// scanned objects, each with the width it was printed at.
    ///
    /// The files travel down the cable, so the `.swift` sketch carries the whole
    /// piece and a phone that has never seen it before knows what to look for the
    /// moment it connects. Like `use(_:)` the declaration is remembered and said
    /// again on every connect.
    ///
    /// ```swift
    /// override func setup() {
    ///     device.use(.markers)
    ///     device.look(for: [try! PhoneReference.picture(resource: "poster", withExtension: "png",
    ///                                                   in: .module, printedWidth: 0.3)])
    ///     device.start()
    /// }
    /// ```
    ///
    /// A declared library replaces whatever the phone was looking for, including
    /// the files somebody dropped into the app's own folder. Declaring an empty
    /// list means "look for nothing"; a sketch that never declares one leaves the
    /// folder in charge, and the phone goes back to it when the cable comes out.
    /// At most `PhoneWire.maxReferences` travel; the rest are dropped.
    public func look(for references: [PhoneReference]) {
        if let ownSensors { return ownSensors.look(for: references) }
        reader.declare(references: references)
    }

    /// What the phone says it is doing, or `nil` before it has said anything: the
    /// mode it is running, whether the device can do it at all, how many references
    /// it is looking for, and the sentences its own screen is showing.
    ///
    /// This is the answer to `use(_:)` and `look(for:)`, and it is worth reading
    /// after either. A picture ARKit finds too plain to recognize is refused on the
    /// phone, and `notes` is the only place the Mac hears about it.
    public var latestState: PhoneState? { reader.latestState.map(PhoneState.init) }

    // MARK: - FrameSource / VideoFeed (the World-mode color feed)

    /// The analysis tap (`FrameSource`): the live color frame, delivered on the
    /// reader thread so a vision tracker can run over the phone's World-mode camera.
    public var frameTap: FrameTap? {
        didSet { reader.setTap(frameTap) }
    }

    /// The latest World-mode color frame as a drawable `Image` (`VideoFeed`).
    public var frame: Image? { latestFrame?.color }

    /// The pixel size of the latest World-mode color frame (`VideoFeed`).
    public var frameSize: Vector2? {
        guard let box = reader.latestDepth else { return nil }
        if let color = box.color { return Vector2(Double(color.width), Double(color.height)) }
        return recording?.sensorPictureSize
    }

    /// The notice to show before frames arrive — reflects the live connection state
    /// (no device, refused, reconnecting). For a recording it says why nothing
    /// is playing.
    public var waitingMessage: String {
        if let ownSensors { return ownSensors.waitingMessage }
        guard recording != nil else {
            // A device nobody started is not connecting, and one that was
            // stopped is not reconnecting: say what to do instead.
            guard isStarted else { return "Call start() to read the phone." }
            return reader.statusMessage ?? "Connecting to the phone…"
        }
        if !isFeeding { return "Call start() to play the recording." }
        return "The recording is not playing. Keep the device in a property of the sketch."
    }

    // MARK: - Playing a recording

    /// Take in whatever the recording holds up to the frame it now stands on.
    ///
    /// Playing forward takes the records since the last frame. A frame behind
    /// the last one taken (a loop, a seek backward) starts from the recording's
    /// first record, so what adds up over a recording (the room's blocks, its
    /// surfaces) is exactly what it was on that frame.
    private func feed(_ recording: PhoneRecording) {
        let frame = recording.frameIndex
        guard frame != fedFrame else { return }
        var start = fedThrough + 1
        if let fedFrame, frame < fedFrame {
            reader.resetForReplay()
            start = 0
        }
        let end = recording.entryEnd(forFrame: frame)
        if start < end {
            for index in recording.entriesToFeed(start ..< end) {
                if let message = recording.message(atEntry: index) { reader.ingest(message) }
            }
        }
        fedThrough = end - 1
        fedFrame = frame
        // A vision tracker reading this device sees the frame the sketch is
        // about to draw, from the thread that drives the frame, so it answers
        // on the same frames in every run.
        if let frameTap, let picture = recording.uprightCGImage(at: frame) {
            frameTap(picture)
        }
    }
}

// MARK: The sketch's clock

/// The per-frame advance pass (the one that steps `@Eased` and `Timeline`)
/// hands the device the sketch's clock, and a device that plays a recording
/// moves the recording to it and takes in that frame. A device on the cable
/// has nothing to follow. The conformance is main-actor isolated, matching the
/// pass that calls it.
extension PhoneDevice: @MainActor FrameAdvancing {
    package func advance(by dt: Double) {}

    package func advance(to time: Double) {
        guard let recording, isFeeding else { return }
        recording.follow(clock: time)
        feed(recording)
        recording.soundFollows(clock: time, isHushed: transportMuted)
    }
}

/// The recording's own sound in an export. The sketch holds the device, which
/// is how an export finds what makes sound, so the device answers for the
/// recording it plays. A device on the cable, and one whose recording was made
/// without the microphone, has nothing to say and gives the export no track.
extension PhoneDevice: @MainActor ExportAudioSource, @MainActor TransportMutable {
    package var hasSoundToExport: Bool { recording?.hasSound ?? false }

    package func renderExportAudio(upTo seconds: Double, sampleRate: Double) -> [Float] {
        recording?.renderSound(upTo: seconds, sampleRate: sampleRate) ?? []
    }
}

/// Owns the usbmuxd connection and the background read loop, decoding framed
/// messages off the main thread and handing the latest of each kind across a lock —
/// a serial-producer / locked-reader model.
/// `@unchecked Sendable`: its mutable state lives behind the lock, and the read
/// thread touches nothing main-actor-isolated (the executor-assertion lesson).
final class PhoneStreamReader: @unchecked Sendable {

    private struct State {
        var latestPoses: [PhonePoseSample] = []
        var latestFaces: [PhoneFaceSample] = []
        var latestHands: [PhoneHandSample] = []
        var latestTexts: [PhoneTextSample] = []
        var latestMarkers: [PhoneMarkerSample] = []
        var latestWand: PhoneWandSample?
        var latestMotion: PhoneMotionSample?
        var latestDepth: PhoneDepthFrameBox?
        var depthSequence = 0
        var latestSegmentation: PhoneSegmentationBox?
        var segSequence = 0
        var latestSaliency: PhoneSaliencyBox?
        var saliencySequence = 0
        var latestFlow: PhoneFlowBox?
        var flowSequence = 0
        var sceneMesh = PhoneSceneMesh()
        var sceneMeshVersion: Int?
        var sceneMeshScan: UInt32?
        var planes = PhonePlanes()
        var planesVersion: Int?
        var planesScan: UInt32?
        var latestLight: PhoneLightSample?
        var latestAir: PhoneAirSample?
        var latestState: PhoneStateSample?
        var latestCamera: PhoneCameraSample?
        /// What the sketch has asked for, kept whether or not a phone is attached.
        /// The declarations are the durable intent; the connection is not, so both
        /// are re-sent on every connect and a cable plugged in later just works.
        var declaredMode: PhoneCaptureMode?
        var declaredReferences: [PhoneReference]?
        /// Framed request bytes waiting to go out, drained by the read thread.
        var pending: [Data] = []
        var tap: FrameTap?
        var connected = false
        var message: String? = "Connecting to the phone…"
        var running = false
        var fd: Int32 = -1
    }

    private let port: UInt16
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    /// The device's ears, fed straight from the read thread: the object keeps
    /// its own lock and its reads happen on the main actor.
    private let sounds: PhoneSounds
    /// The device's touch surface, fed the same way and for the same reason.
    private let touches: PhoneTouches
    /// The device's read of what faces are doing, fed the same way.
    private let expressions: PhoneExpressions

    init(port: UInt16, sounds: PhoneSounds, touches: PhoneTouches, expressions: PhoneExpressions) {
        self.port = port
        self.sounds = sounds
        self.touches = touches
        self.expressions = expressions
    }

    // MARK: Public surface (read from the main actor)

    var latestPoses: [PhonePoseSample] { lock.withLock { $0.latestPoses } }
    var latestFaces: [PhoneFaceSample] { lock.withLock { $0.latestFaces } }
    var latestHands: [PhoneHandSample] { lock.withLock { $0.latestHands } }
    var latestTexts: [PhoneTextSample] { lock.withLock { $0.latestTexts } }
    var latestMarkers: [PhoneMarkerSample] { lock.withLock { $0.latestMarkers } }
    var latestWand: PhoneWandSample? { lock.withLock { $0.latestWand } }
    var latestMotion: PhoneMotionSample? { lock.withLock { $0.latestMotion } }
    var latestDepth: PhoneDepthFrameBox? { lock.withLock { $0.latestDepth } }
    var latestSegmentation: PhoneSegmentationBox? { lock.withLock { $0.latestSegmentation } }
    var latestSaliency: PhoneSaliencyBox? { lock.withLock { $0.latestSaliency } }
    var latestFlow: PhoneFlowBox? { lock.withLock { $0.latestFlow } }
    var latestPose3D: simd_float4x4? { lock.withLock { $0.latestDepth?.transform } }
    var sceneMesh: PhoneSceneMesh { lock.withLock { $0.sceneMesh } }
    var sceneMeshVersion: Int? { lock.withLock { $0.sceneMeshVersion } }
    var planes: PhonePlanes { lock.withLock { $0.planes } }
    var planesVersion: Int? { lock.withLock { $0.planesVersion } }
    var latestLight: PhoneLightSample? { lock.withLock { $0.latestLight } }
    var latestAir: PhoneAirSample? { lock.withLock { $0.latestAir } }
    var latestState: PhoneStateSample? { lock.withLock { $0.latestState } }
    var latestCamera: PhoneCameraSample? { lock.withLock { $0.latestCamera } }
    var declaredMode: PhoneCaptureMode? { lock.withLock { $0.declaredMode } }
    var isConnected: Bool { lock.withLock { $0.connected } }
    var statusMessage: String? { lock.withLock { $0.message } }

    // MARK: Declaring (the Mac-to-phone direction)

    /// Remember the mode the sketch wants and send it, now if a phone is attached
    /// and otherwise on the next connect.
    ///
    /// Saying the same thing twice sends nothing. That is what makes a call from
    /// `draw()` harmless, and it is also the person keeping the last word: once the
    /// ask has been made, a tap on the phone is not argued with.
    func declare(mode: PhoneCaptureMode) {
        lock.withLock { state in
            guard state.declaredMode != mode else { return }
            state.declaredMode = mode
            state.pending.append(PhoneWire.encode(.mode(mode)))
        }
    }

    /// Remember the library the sketch declared and send it, now or on the next
    /// connect. An empty list is a declaration too: it tells the phone to look for
    /// nothing rather than to fall back to its own folder.
    ///
    /// Declaring the same set twice sends nothing, which matters more here than it
    /// does for a mode: a reference picture is most of what this wire ever carries,
    /// and a `look(for:)` left in `draw()` would otherwise send it every frame.
    func declare(references: [PhoneReference]) {
        let unchanged = lock.withLock { $0.declaredReferences == references }
        guard !unchanged else { return }
        let frames = Self.frames(for: references)
        lock.withLock { state in
            state.declaredReferences = references
            state.pending.append(contentsOf: frames)
        }
    }

    /// The frames one declaration takes: the count, then the references in order.
    private static func frames(for references: [PhoneReference]) -> [Data] {
        let capped = Array(references.prefix(PhoneWire.maxReferences))
        return [PhoneWire.encode(.library(count: capped.count))]
            + capped.map { PhoneWire.encode(.reference($0)) }
    }

    func setTap(_ tap: FrameTap?) { lock.withLock { $0.tap = tap } }

    func resetSceneMesh() {
        lock.withLock { state in
            state.sceneMesh.reset()
            state.sceneMeshVersion = (state.sceneMeshVersion ?? 0) + 1
        }
    }

    func resetPlanes() {
        lock.withLock { state in
            state.planes.reset()
            state.planesVersion = (state.planesVersion ?? 0) + 1
        }
    }

    func start() {
        let alreadyRunning = lock.withLock { state -> Bool in
            if state.running { return true }
            state.running = true
            return false
        }
        guard !alreadyRunning else { return }
        Thread.detachNewThread { [weak self] in self?.run() }
    }

    func stop() {
        let fd = lock.withLock { state -> Int32 in
            state.running = false
            let fd = state.fd
            state.fd = -1
            state.connected = false
            state.message = nil     // what a stopped reader last ran into is not news
            return fd
        }
        touches.releaseAll()
        if fd >= 0 { close(fd) }   // breaks a blocking read
    }

    // MARK: Background loop

    private var isRunning: Bool { lock.withLock { $0.running } }

    private func run() {
        while isRunning {
            let fd: Int32
            do {
                fd = try USBMux.connect(toPort: port)
            } catch {
                // A connection attempt still in flight when `stop()` ran
                // leaves no sentence behind for the next start to open on.
                lock.withLock {
                    $0.connected = false
                    if $0.running { $0.message = Self.message(for: error) }
                }
                Thread.sleep(forTimeInterval: 1.0)
                continue
            }
            // A read timeout so the loop re-checks `running` even when frames stall,
            // and a send timeout so a phone that stops reading can't park this
            // thread inside a write it will never finish.
            var tv = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            // Say again what the sketch asked for. The declarations outlive any one
            // connection, so plugging the cable in (or launching the app) after the
            // sketch started is the same as having done it first.
            lock.withLock { state in
                state.fd = fd
                state.connected = true
                state.message = nil
                // Replace rather than append: anything queued while there was no
                // connection is part of a declaration this rebuilds in full, and a
                // reference picture is the heaviest thing on the wire to send twice.
                state.pending.removeAll(keepingCapacity: true)
                if let mode = state.declaredMode {
                    state.pending.append(PhoneWire.encode(.mode(mode)))
                }
                if let references = state.declaredReferences {
                    state.pending.append(contentsOf: Self.frames(for: references))
                }
            }

            readLoop: while isRunning {
                // Requests go out on this thread, between reads, so the socket is
                // touched by exactly one thread and the second direction adds no
                // lifetime hazard of its own. A declaration is a handful of frames
                // on connect, so the wait it costs a read is paid once.
                guard sendPending(fd) else { break readLoop }
                switch readMessage(fd) {
                case .message(let message):
                    arrive(message)
                case .skip:
                    continue            // a bad frame, but the stream is still in sync
                case .desync:
                    break readLoop      // framing lost — drop and reconnect
                }
            }

            // Close the fd only if it's still ours. If stop() already reset
            // state.fd and closed it, an unconditional close here would
            // double-close a descriptor another thread may have reused
            // (mirrors stop()'s own guard).
            let stillOurs = lock.withLock { state -> Bool in
                let stillOurs = state.fd == fd
                if stillOurs { state.fd = -1 }
                state.connected = false
                // What the phone said it was doing describes a phone that is no
                // longer there, and the frames waiting to go out belong to a socket
                // that is closing; the reconnect says all of it again.
                state.latestState = nil
                state.pending.removeAll(keepingCapacity: true)
                if state.running { state.message = "Reconnecting to the phone…" }
                return stillOurs
            }
            // The phone sends touches only on a change, so a finger that was
            // down when the cable came out would otherwise stay down forever.
            touches.releaseAll()
            // Nothing waits on a picture from a connection that has gone.
            releaseHeld()
            if stillOurs { close(fd) }
            if isRunning { Thread.sleep(forTimeInterval: 0.5) }
        }
    }

    // MARK: Holding what was read from a frame until its picture is here

    /*
     The camera's picture crosses the cable as video on its own connection, and
     it reaches a sketch a few frames after the readings taken from the same
     frame do: a face's mesh, a body, the hands, a depth map are small or are
     sent the moment they are found, and a picture has to be compressed, sent,
     decoded, and turned. Drawn as they arrive, a face's mesh would sit a few
     frames ahead of the face in the picture and slide on it whenever the head
     moves.

     So while the picture is arriving, a reading that was taken from a camera
     frame waits here until the picture of that frame (or a later one) is the
     newest decoded, and only then becomes the latest of its kind. What a
     sketch reads then belongs to one frame, the way it does out of a
     recording. Nothing waits when no picture is arriving, so a sketch that
     reads no picture gets every reading the moment it lands.

     Only readings taken from a camera frame wait. The phone's motion, its
     touches, its sounds, its state, the room's surfaces and blocks (which are
     places in the room and do not move with the picture), and the light go
     straight through.
     */

    /// How long after the last decoded picture the picture still counts as
    /// arriving. Past it nothing is held, so a picture that stops (the sketch
    /// stopped reading it, the phone left its camera mode) never strands a
    /// reading.
    static let pictureArrivesFor: TimeInterval = 0.25

    /// The most readings that wait at once. One more lets the oldest through.
    static let maxHeld = 240

    private struct Held {
        var time: Double
        var message: PhoneMessage
    }

    /// Serializes taking messages in, since two threads now do it: the cable's
    /// read thread, and the camera decoder's when a picture lets readings go.
    private let intake = NSLock()
    // Under `intake`:
    private var held: [Held] = []
    private var pictureTime: Double?
    private var pictureSeenAt: TimeInterval = 0

    /// Take one message off the cable: straight in, or held for its picture.
    func arrive(_ message: PhoneMessage, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        intake.lock()
        defer { intake.unlock() }
        guard let clock = pictureTime, now - pictureSeenAt <= Self.pictureArrivesFor else {
            pictureTime = nil
            drainHeld()
            return ingest(message)
        }
        guard case .with(let stamp) = message.pictureStep else { return ingest(message) }
        // An empty list (nobody in view) has no time of its own; it belongs
        // with whatever was read before it.
        let time = stamp ?? held.last?.time ?? clock
        if held.isEmpty, time <= clock + Self.sameFrame {
            ingest(message)
        } else {
            held.append(Held(time: time, message: message))
            if held.count > Self.maxHeld { ingest(held.removeFirst().message) }
        }
    }

    /// The camera feed decoded a picture taken at `time`, or (`nil`) let go of
    /// its connection. Called on the decoder's thread.
    func pictureArrived(at time: Double?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        intake.lock()
        defer { intake.unlock() }
        guard let time else {
            pictureTime = nil
            return drainHeld()
        }
        pictureTime = time
        pictureSeenAt = now
        while let first = held.first, first.time <= time + Self.sameFrame {
            ingest(held.removeFirst().message)
        }
    }

    /// Two capture times this close are one frame: the phone stamps a reading
    /// with the time of the frame it was read from, to the bit.
    private static let sameFrame = 0.0005

    /// Let everything that is waiting through, in order. Under `intake`.
    private func drainHeld() {
        guard !held.isEmpty else { return }
        let waiting = held
        held.removeAll(keepingCapacity: true)
        for entry in waiting { ingest(entry.message) }
    }

    /// Let everything that is waiting through, from outside the intake.
    private func releaseHeld() {
        intake.lock()
        defer { intake.unlock() }
        pictureTime = nil
        drainHeld()
    }

    /// How many readings are waiting on a picture. For the tests.
    var heldCount: Int {
        intake.lock()
        defer { intake.unlock() }
        return held.count
    }

    // MARK: Taking a message in

    /// Take one decoded message into the latest of its kind. The cable's read
    /// thread calls this for every frame it reads, and a recording calls it for
    /// every record it plays, so both sources reach a sketch through one path.
    ///
    /// The heavy decodes (a JPEG, a block of the room placed in the world) run
    /// here, outside the lock, on whichever thread is calling.
    func ingest(_ message: PhoneMessage) {
        switch message {
        case .depth(let sample):
            // Decode the RGBD frame (JPEG + intrinsics) on this thread, off
            // the main actor (the executor-assertion lesson), then fire the
            // FrameSource tap with the color image.
            let seq = lock.withLock { state -> Int in state.depthSequence += 1; return state.depthSequence }
            if let box = decodePhoneDepth(sample, sequence: seq) {
                let tap = lock.withLock { state -> FrameTap? in
                    state.latestDepth = box
                    return state.tap
                }
                // A frame out of a recording carries no color of its own; the
                // device hands the tap that frame of the video instead.
                if let color = box.color { tap?(color) }
            }
        case .segmentation(let sample):
            // JPEG-decode the color on this thread (off the main actor), then
            // store the boxed frame; the matte/cutout images are built lazily
            // on the main actor when the sketch reads them.
            let seq = lock.withLock { state -> Int in state.segSequence += 1; return state.segSequence }
            if let box = decodePhoneSegmentation(sample, sequence: seq) {
                lock.withLock { $0.latestSegmentation = box }
            }
        case .saliency(let sample):
            // JPEG-decode the color on this thread (off the main actor), then
            // store the boxed reading; the heat-map and frame images are built
            // lazily on the main actor when the sketch reads them.
            let seq = lock.withLock { state -> Int in state.saliencySequence += 1; return state.saliencySequence }
            if let box = decodePhoneSaliency(sample, sequence: seq) {
                lock.withLock { $0.latestSaliency = box }
            }
        case .flow(let sample):
            // Stand the map upright, build the field, and JPEG-decode the
            // color on this thread (off the main actor); the frame image
            // is built lazily on the main actor when the sketch reads it.
            let seq = lock.withLock { state -> Int in state.flowSequence += 1; return state.flowSequence }
            if let box = decodePhoneFlow(sample, sequence: seq) {
                lock.withLock { $0.latestFlow = box }
            }
        case .sceneMesh(let sample):
            // Place the block into world space on this thread, off the main
            // actor and outside the lock (a block carries thousands of
            // vertices, and the lock is held by every read in draw()).
            let chunk = sample.isRemoved ? nil : phoneSceneChunk(from: sample)
            guard sample.isRemoved || chunk != nil else { return }
            lock.withLock { state in
                // A new run of the scanner resets the phone's world origin,
                // so blocks from the run before it are in a space that no
                // longer exists. Drop the old room rather than mixing them.
                if state.sceneMeshScan != sample.scan {
                    state.sceneMeshScan = sample.scan
                    state.sceneMesh.reset()
                }
                if let chunk {
                    state.sceneMesh.apply(chunk)
                } else {
                    state.sceneMesh.remove(sample.id)
                }
                state.sceneMeshVersion = (state.sceneMeshVersion ?? 0) + 1
            }
        case .sound(let sample):
            // The ears keep their own state under their own lock; the
            // threshold crossing is judged there, off the main actor.
            sounds.hear(sample)
        case .touch(let sample):
            // The surface keeps its own state under its own lock, the
            // ears' shape: the landings are found there, off the main
            // actor, so a tap between two draws is never missed.
            touches.feel(sample)
        case .plane(let sample):
            // Place the surface into world space on this thread, off the main
            // actor and outside the lock, the way a mesh block is.
            let plane = sample.isRemoved ? nil : phonePlane(from: sample)
            guard sample.isRemoved || plane != nil else { return }
            lock.withLock { state in
                // A new run of the scanner moves the world origin, so surfaces
                // from the run before it describe a space that is gone.
                if state.planesScan != sample.scan {
                    state.planesScan = sample.scan
                    state.planes.reset()
                }
                if let plane {
                    state.planes.apply(plane)
                } else {
                    state.planes.remove(sample.id)
                }
                state.planesVersion = (state.planesVersion ?? 0) + 1
            }
        case .face(let faces):
            // What the faces are doing is judged here, on every reading as it
            // lands, so an expression that begins and ends between two draws
            // is still an event.
            expressions.see(faces)
            lock.withLock { $0.latestFaces = faces }
        default:
            lock.withLock { state in
                switch message {
                case .motion(let m): state.latestMotion = m
                case .pose(let p): state.latestPoses = p
                case .hands(let h): state.latestHands = h
                case .texts(let t): state.latestTexts = t
                case .markers(let m): state.latestMarkers = m
                case .wand(let w): state.latestWand = w
                case .light(let l): state.latestLight = l
                case .air(let a): state.latestAir = a
                case .state(let st): state.latestState = st
                case .camera(let c): state.latestCamera = c
                case .cameraPicture:
                    break   // travels on the camera connection, to the camera feed
                case .depth, .segmentation, .saliency, .flow, .sceneMesh, .plane,
                     .sound, .touch, .face:
                    break   // handled above
                }
            }
        }
    }

    /// Forget everything taken in so far, so a recording that starts over (a
    /// loop, a seek backward) builds its state again from its first record.
    func resetForReplay() {
        lock.withLock { state in
            state.latestPoses = []
            state.latestFaces = []
            state.latestHands = []
            state.latestTexts = []
            state.latestMarkers = []
            state.latestWand = nil
            state.latestMotion = nil
            state.latestDepth = nil
            state.latestSegmentation = nil
            state.latestSaliency = nil
            state.latestFlow = nil
            state.latestLight = nil
            state.latestAir = nil
            state.latestState = nil
            state.latestCamera = nil
            if state.sceneMeshVersion != nil {
                state.sceneMesh.reset()
                state.sceneMeshVersion = (state.sceneMeshVersion ?? 0) + 1
            }
            state.sceneMeshScan = nil
            if state.planesVersion != nil {
                state.planes.reset()
                state.planesVersion = (state.planesVersion ?? 0) + 1
            }
            state.planesScan = nil
        }
        touches.releaseAll()
        expressions.reset()
    }

    /// Write whatever the sketch has declared since the last look. Returns false
    /// when a write could not finish, which means the connection is gone.
    private func sendPending(_ fd: Int32) -> Bool {
        let frames = lock.withLock { state -> [Data] in
            defer { state.pending.removeAll(keepingCapacity: true) }
            return state.pending
        }
        for frame in frames {
            guard USBMux.writeFully(fd, frame) else { return false }
        }
        return true
    }

    private enum ReadOutcome { case message(PhoneMessage), skip, desync }

    private func readMessage(_ fd: Int32) -> ReadOutcome {
        let headerData = USBMux.readFully(fd, PhoneWire.headerByteCount)
        guard headerData.count == PhoneWire.headerByteCount,
              let header = PhoneHeader.parse(headerData) else { return .desync }

        let payload = header.payloadLength > 0
            ? USBMux.readFully(fd, header.payloadLength) : Data()
        guard payload.count == header.payloadLength else { return .desync }

        guard let message = PhoneWire.decode(header: header, payload: payload) else { return .skip }
        return .message(message)
    }

    private static func message(for error: Error) -> String {
        guard let muxError = error as? USBMux.USBMuxError else { return "\(error)" }
        switch muxError {
        case .noDevice:
            return "Connect an iPhone over USB."
        case .socketUnavailable:
            return "Can't reach the USB service (usbmuxd)."
        case .connectFailed(3):
            return "Launch the Ollin capture app on the iPhone."
        case .connectFailed, .handshakeFailed:
            return "Waiting for the Ollin capture stream…"
        }
    }
}

/// Whether a message was read from a camera frame, and which.
enum PhonePictureStep {
    /// Not read from a camera frame: it never waits on a picture.
    case free
    /// Read from the camera frame taken at this time, or from no frame it can
    /// name (an empty list, which says only that nothing is in view).
    case with(Double?)
}

extension PhoneMessage {
    /// The camera frame this message was read from, for the kinds that are read
    /// from one. Those are the ones a sketch draws over the picture and expects
    /// to sit on it.
    var pictureStep: PhonePictureStep {
        switch self {
        case .pose(let bodies): return .with(bodies.first?.timestamp)
        case .face(let faces): return .with(faces.first?.timestamp)
        case .hands(let hands): return .with(hands.first?.timestamp)
        case .texts(let texts): return .with(texts.first?.timestamp)
        case .markers(let markers): return .with(markers.first?.timestamp)
        case .wand(let wand): return .with(wand.timestamp)
        case .depth(let depth): return .with(depth.timestamp)
        case .segmentation(let matte): return .with(matte.timestamp)
        case .saliency(let saliency): return .with(saliency.timestamp)
        case .flow(let flow): return .with(flow.timestamp)
        case .motion, .sceneMesh, .plane, .light, .sound, .touch, .air, .state, .camera,
             .cameraPicture:
            return .free
        }
    }
}
