import SwiftUI
import ARKit
import simd

/// **Ollin Capture**, Ollin's own iPhone sensor app. The phone runs ARKit (body
/// pose, face, rear-LiDAR scene depth, person segmentation, the reconstructed room
/// surface with the flat planes in it, and the room's own light) on its Neural
/// Engine, plus the 21-joint hand skeletons, the readable text in view, and a map
/// of where the picture draws the eye (Vision over the ARKit frames, lifted to 3D
/// through the LiDAR depth), how the picture is moving (Vision's optical flow
/// between consecutive frames), a front-camera
/// selfie matte (Vision, no ARKit), the sounds its microphone hears, named on the
/// phone (SoundAnalysis, behind the Hear switch), the air it is standing in
/// (CoreMotion's barometer, behind the Air switch), every finger on its own screen
/// (Touch mode, no camera at all), and CoreMotion device motion, and
/// streams them to a tethered Mac over USB. With no cable at all, Record writes
/// the same stream to a folder in the app's own documents, with the camera's
/// video beside it, for a sketch on the Mac to play back. In Sketch mode it runs the other way
/// as well: the screen shows a sketch the Mac is running, sent down the cable as
/// video, and the fingers on it go back (usbmuxd → `PhoneWire.streamPort`), where an Ollin
/// sketch reads them in `draw()` via `OllinPhone`'s `PhoneDevice`. A sketch that reads the
/// camera's picture gets it as video on a connection of its own, in every mode that runs
/// an ARKit session, and one that shows itself on the screen while such a mode runs makes
/// the phone its viewfinder.
@main
struct OllinCaptureApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

/// Which on-device sensor runs. Body, World, Segment, Room, Hands, and Text use
/// the rear camera through ARKit; Face the front TrueDepth camera through ARKit;
/// Selfie the front camera through a plain capture session plus Vision. Only one
/// camera session runs at a time, so they are mutually exclusive and the app runs
/// one at a time. World streams a LiDAR RGBD frame (depth + color + pose); Body a
/// skeleton; Face the expression mesh; Segment a person matte (+ color) for a
/// silhouette/cutout; Selfie the same matte from the front camera, mirrored like
/// the preview; Room the reconstructed surface, block by block, with each triangle
/// labeled, and the flat planes found alongside it; Hands the 21-joint hand
/// skeletons in view, lifted to metric 3D through the LiDAR depth where the device
/// has it; Text the lines it can read in the scene, their corners lifted the same
/// way; Markers the reference pictures and scanned objects it knows, each reported
/// where it stands in the room.
///
/// Wand is the one mode that reports the person rather than the room: the phone's
/// own place and heading, with the thumb on the screen beside it, so a sketch on
/// the Mac can be pointed at and pressed.
///
/// Attention maps where the rear camera's picture draws the eye (Vision's
/// attention model over the ARKit frames): a coarse heat map, the regions it
/// peaks in, and the matching color frame, with each region's center lifted to
/// 3D through the LiDAR depth where the device has it.
///
/// Flow measures how the rear camera's picture is moving (Vision's optical flow
/// between consecutive ARKit frames): a dense field of motion vectors at a
/// bounded size and the matching color frame, needing no LiDAR.
///
/// Touch is the one mode that runs no sensor at all: the screen is the sensor.
/// The pad under the modes takes every finger at once and streams where each
/// one sits, how wide it is, how hard it presses where the glass can tell, and
/// how long it has been down. No camera session runs, which is what keeps the
/// phone cool and its battery alive through a long set.
///
/// Sketch is Touch turned into a screen: the Mac sends the sketch it is running as
/// video, the phone shows it full screen, and the fingers on the picture go back
/// as the sketch's input. No camera runs in it either.
///
/// The same screen comes up over any other mode while a sketch is sending its
/// frames (the viewfinder): the mode keeps running under it, and the person
/// holding the phone can put the picture away and bring it back.
///
/// The room's light streams in every ARKit mode, so it is not a mode of its own.
/// Selfie runs no ARKit session, so it is the one mode with no light readings.
///
/// Hearing is not a mode either: the sound classifier needs no camera, so it runs
/// beside whichever mode is on, behind its own switch, since the microphone asks
/// its own permission. The barometer is the second such switch, for the same
/// reason: it needs no camera, and the altimeter asks its own permission.
///
/// The list itself lives in `PhoneWire.swift`, the file this app and the Mac
/// satellite share, because the mode now travels both ways: it comes back in the
/// state message, and a sketch on the Mac can ask for one.
typealias CaptureMode = PhoneCaptureMode

/// Owns the network server and the sensor streamers, and publishes the live status
/// the screen shows. `@MainActor` — the AR/motion callbacks land on main.
@MainActor
@Observable
final class SensorStreamer {

    var clientCount = 0
    var mode: CaptureMode = .body
    var bodyTracked = false
    var jointCount = 0
    var faceTracked = false
    var topExpression = ""
    var depthTracked = false
    var depthInfo = ""
    var segTracked = false
    var segInfo = ""
    var selfiePresent = false
    var selfieInfo = ""
    var meshTracked = false
    var meshInfo = ""
    var planeInfo = ""
    var handsTracked = false
    var handsInfo = ""
    var textTracked = false
    var textInfo = ""
    var markersFound = false
    var markerInfo = ""
    var wandTracked = false
    var wandInfo = ""
    var attentionLive = false
    var attentionInfo = ""
    var flowLive = false
    var flowInfo = ""
    var touchLive = false
    var touchInfo = ""
    /// The mode to go back to when the person leaves Sketch mode's full screen.
    private(set) var modeBeforeSketch: CaptureMode = .touch
    /// What the phone is looking for, and what it could not use, for the screen.
    var markerReferences: [MarkerReference] = []
    var markerNotes: [String] = []
    /// Whether a sketch on the Mac declared that library, rather than somebody
    /// dropping files into the app's own folder.
    var markersAreDeclared = false
    var lightInfo = ""
    var lightLive = false
    /// Whether the phone is naming the sounds it hears. The switch on the screen
    /// sets it; it is remembered across launches so an installation that wants
    /// the ears keeps them.
    var hearing = false {
        didSet {
            guard hearing != oldValue else { return }
            UserDefaults.standard.set(hearing, forKey: Self.hearingKey)
            if hearing {
                soundLive = false
                soundInfo = ""
                sound.start()
            } else {
                sound.stop()
                soundLive = false
                soundInfo = ""
            }
        }
    }
    var soundLive = false
    var soundInfo = ""
    private static let hearingKey = "hearing"
    /// Whether the phone is reading the air around it. A switch rather than a
    /// mode for the same reason Hear is: it needs no camera, and the altimeter
    /// asks its own permission. Remembered across launches.
    var reading = false {
        didSet {
            guard reading != oldValue else { return }
            UserDefaults.standard.set(reading, forKey: Self.airKey)
            if reading {
                airLive = false
                airInfo = ""
                air.start()
            } else {
                air.stop()
                airLive = false
                airInfo = ""
            }
        }
    }
    var airLive = false
    var airInfo = ""
    private static let airKey = "air"
    var gravity = SIMD3<Float>(0, 0, 0)
    var motionLive = false
    var status = "Starting…"
    /// Whether a recording is being written, and what the screen says about it
    /// (or about the last one). Mirrored from the recorder, which is not
    /// observable on its own.
    var recording = false
    var recordingInfo = ""

    let bodySupported = ARBodyTrackingConfiguration.isSupported
    let faceSupported = ARFaceTrackingConfiguration.isSupported
    let depthSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    let segSupported = ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentation)
    let selfieSupported = SelfieStreamer.hasFrontCamera
    let meshSupported = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
    let handsLift = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    let textLift = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    let attentionLift = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    let airSupported = AirStreamer.isSupported

    /// Whether a sketch on the Mac is sending its own frames for this screen (a
    /// client is on the picture port).
    var sketchIsOnTheCable = false
    /// Whether the person holding the phone put the sketch's picture away. It
    /// lasts until the sketch leaves the cable; a sketch that arrives then is a
    /// new one, and is shown.
    var sketchIsPutAway = false
    /// Whether the screen is given over to the sketch's frames: always in Sketch
    /// mode, and in any other mode while a sketch is sending them and has not
    /// been put away, which is the phone as a viewfinder.
    var showsSketch: Bool { mode == .sketch || (sketchIsOnTheCable && !sketchIsPutAway) }
    /// What the screen says about the camera's video going to the Mac, or empty
    /// when no sketch is asking for it.
    var cameraVideoInfo = ""

    private var server: SensorServer?
    /// The connection pictures arrive on. It keeps only its newest client, so a
    /// sketch reloaded on the Mac takes the screen over from the one before it.
    private var pictureServer: SensorServer?
    /// The camera's video, to a sketch that reads the picture, on its own port.
    private var cameraVideo: CameraVideoStreamer?
    private var cameraVideoReported: TimeInterval = 0
    private let ar = ARStreamer()
    private let face = FaceStreamer()
    private let depth = DepthStreamer()
    private let seg = SegmentationStreamer()
    private let selfie = SelfieStreamer()
    private let room = RoomStreamer()
    private let hands = HandStreamer()
    private let text = TextStreamer()
    private let markers = MarkerStreamer()
    /// The one streamer the screen writes into rather than only reading: the pad
    /// under the thumb is part of this sensor, so the view reaches it directly.
    let wand = WandStreamer()
    private let attention = SaliencyStreamer()
    private let flow = FlowStreamer()
    /// The second streamer the screen writes into rather than only reading: in
    /// Touch mode the glass *is* the sensor, so the pad reaches it directly.
    let touch = TouchStreamer()
    /// The sketch's picture in Sketch mode, fed from its own connection.
    let screen = SketchScreen()
    private let sound = SoundStreamer()
    private let air = AirStreamer()
    private let motion = MotionStreamer()
    /// Writes the stream to a folder when Record is on, cable or no cable.
    private let recorder = Recorder()
    /// The camera's frames of this run of the app, counted for the cable.
    private var cameraFrames: UInt32 = 0
    /// Why the running mode's session failed, or `nil` while it has not. The
    /// mode's status shows it until a frame arrives or the mode changes.
    private var cameraFailure: String?
    /// The mode's own status sentence, to go back to when a failed session
    /// delivers a frame again.
    private var statusBeforeFailure = ""

    /// How many blocks of the room have gone out, and how many were dropped for
    /// being too big to carry, so the screen can report both.
    private var meshBlocksSent = 0
    private var meshBlocksSkipped = 0
    /// The flat surfaces reported so far, and how many of them are still live, so the
    /// screen can say what the phone has found.
    private var planesSent = 0
    private var livePlanes: Set<UUID> = []
    private var started = false
    /// Assembles a declared library out of the frames that carry it. The rule is
    /// in the shared wire file, so the Mac's tests pin what the phone does here.
    private var inbox = PhoneLibraryInbox()
    /// The last state sent, so the answer goes out when something changes rather
    /// than on a timer.
    private var lastState: PhoneStateSample?

    func start() {
        guard !started else { return }
        started = true
        UIApplication.shared.isIdleTimerDisabled = true   // keep streaming while idle

        do {
            let server = try SensorServer(port: PhoneWire.streamPort) { [weak self] count in
                Task { @MainActor in
                    guard let self else { return }
                    self.clientCount = count
                    // A sketch that just connected has not heard anything yet, so
                    // say where the phone stands before anything changes.
                    if count > 0 {
                        self.sendState(force: true)
                    } else {
                        // Nobody is declaring any more, so the folder takes the
                        // library back and a half-received declaration is dropped.
                        self.inbox = PhoneLibraryInbox()
                        self.markers.use(nil)
                    }
                }
            } onRequest: { [weak self] request in
                Task { @MainActor in self?.apply(request) }
            }
            self.server = server
            // Pictures go straight to the display layer on the server's queue;
            // anything else on this connection is a request like any other.
            let sink = screen.sink
            pictureServer = try SensorServer(port: PhoneWire.picturePort, keepsOnlyNewest: true,
                                             onClientCountChange: { [weak self] count in
                Task { @MainActor in self?.sketchOnTheCable(count > 0) }
            }, onRequest: { [weak self] request in
                if case .picture(let picture) = request {
                    sink.receive(picture)
                } else {
                    Task { @MainActor in self?.apply(request) }
                }
            })
            cameraVideo = try CameraVideoStreamer()
        } catch {
            status = "Couldn't open the listener: \(error.localizedDescription)"
            return
        }

        motion.onSample = { [weak self] sample in
            guard let self else { return }
            self.send(.motion(sample))
            self.motionLive = true
            self.gravity = sample.gravity
        }
        motion.start()

        ar.onBodies = { [weak self] samples in
            guard let self else { return }
            self.send(.pose(samples))
            self.bodyTracked = samples.contains { $0.isTracked }
            self.jointCount = samples.first?.joints.count ?? 0
        }

        face.onFaces = { [weak self] samples in
            guard let self else { return }
            self.send(.face(samples))
            self.faceTracked = samples.contains { $0.isTracked }
            if let primary = samples.first {
                let expr = Self.describe(primary.blendShapes)
                self.topExpression = samples.count > 1 ? "\(samples.count) faces · \(expr)" : expr
            } else {
                self.topExpression = ""
            }
        }

        depth.onDepth = { [weak self] sample in
            guard let self else { return }
            self.send(.depth(sample))
            self.depthTracked = sample.isTracked
            self.depthInfo = "\(sample.depthWidth)×\(sample.depthHeight) · \(sample.colorJPEG.count / 1024) KB"
        }

        seg.onSegmentation = { [weak self] sample in
            guard let self else { return }
            self.send(.segmentation(sample))
            self.segTracked = sample.isTracked
            self.segInfo = "\(sample.matteWidth)×\(sample.matteHeight) · \(sample.colorJPEG.count / 1024) KB"
        }

        // The selfie matte is sent as the same wire kind as the rear-camera one; the Mac
        // reads whichever mode is running through the same accessors.
        selfie.onSegmentation = { [weak self] sample in
            guard let self else { return }
            self.send(.segmentation(sample))
            self.selfiePresent = sample.isTracked
            self.selfieInfo = "\(sample.matteWidth)×\(sample.matteHeight) · \(sample.colorJPEG.count / 1024) KB"
        }

        room.onChunk = { [weak self] sample in
            guard let self else { return }
            self.send(.sceneMesh(sample))
            self.meshBlocksSent += 1
            self.meshTracked = sample.isTracked
            self.meshInfo = "\(self.meshBlocksSent) blocks"
            if self.meshBlocksSkipped > 0 {
                self.meshInfo += " · \(self.meshBlocksSkipped) too big"
            }
        }

        room.onOversized = { [weak self] count in
            self?.meshBlocksSkipped = count
        }

        room.onPlane = { [weak self] sample in
            guard let self else { return }
            self.send(.plane(sample))
            self.planesSent += 1
            if sample.isRemoved { self.livePlanes.remove(sample.id) } else { self.livePlanes.insert(sample.id) }
            self.planeInfo = "\(self.livePlanes.count) found"
        }

        hands.onHands = { [weak self] samples in
            guard let self else { return }
            self.send(.hands(samples))
            self.handsTracked = !samples.isEmpty
            if samples.isEmpty {
                self.handsInfo = "no hands in view"
            } else {
                let lifted = samples.contains { $0.joints.values.contains(where: \.hasWorldPosition) }
                self.handsInfo = "\(samples.count) · \(lifted ? "3D" : "2D")"
            }
        }

        text.onTexts = { [weak self] samples in
            guard let self else { return }
            self.send(.texts(samples))
            self.textTracked = !samples.isEmpty
            if samples.isEmpty {
                self.textInfo = "no text in view"
            } else {
                let lifted = samples.contains(where: \.hasWorldCorners)
                self.textInfo = "\(samples.count) \(samples.count == 1 ? "line" : "lines") · \(lifted ? "3D" : "2D")"
            }
        }

        markers.onMarkers = { [weak self] samples in
            guard let self else { return }
            self.send(.markers(samples))
            let following = samples.filter(\.isTracked)
            self.markersFound = !following.isEmpty
            if following.isEmpty {
                self.markerInfo = self.markerReferences.isEmpty
                    ? "nothing to look for yet"
                    : "looking for \(self.markerReferences.count)"
            } else {
                let names = following.prefix(3).map(\.name).joined(separator: ", ")
                self.markerInfo = "\(following.count) in view · \(names)"
            }
        }

        wand.onWand = { [weak self] sample in
            guard let self else { return }
            self.send(.wand(sample))
            self.wandTracked = sample.isTracked
            var parts = [sample.isTracked ? "tracking" : "finding its place…"]
            if sample.isPressed { parts.append("pressed") }
            parts.append("\(sample.pressCount) presses")
            self.wandInfo = parts.joined(separator: " · ")
        }

        attention.onSaliency = { [weak self] sample in
            guard let self else { return }
            self.send(.saliency(sample))
            self.attentionLive = true
            let lifted = sample.regions.contains(where: \.hasWorldCenter)
            self.attentionInfo = sample.regions.isEmpty
                ? "nothing stands out yet"
                : "\(sample.regions.count) \(sample.regions.count == 1 ? "region" : "regions") · \(lifted ? "3D" : "2D")"
        }

        flow.onFlow = { [weak self] sample in
            guard let self else { return }
            self.send(.flow(sample))
            self.flowLive = true
            self.flowInfo = String(format: "%d×%d · %.0f ms apart", sample.flowWidth, sample.flowHeight,
                                   sample.interval * 1000)
        }

        touch.onTouches = { [weak self] sample in
            guard let self else { return }
            self.send(.touch(sample))
            self.touchLive = true
            if sample.touches.isEmpty {
                self.touchInfo = "nothing on the glass"
            } else {
                let widest = sample.touches.map(\.radius).max() ?? 0
                let count = sample.touches.count
                self.touchInfo = "\(count) \(count == 1 ? "finger" : "fingers")"
                    + String(format: " · widest %.0f%%", widest * 100)
            }
        }

        markers.onLibrary = { [weak self] library in
            guard let self else { return }
            self.markerReferences = library.references
            self.markerNotes = library.notes
            self.markersAreDeclared = library.isDeclared
            self.sendState()
        }

        // The ears need no camera, so they run beside every mode and are never
        // stopped by a mode switch; only the Hear switch starts and stops them.
        sound.onSound = { [weak self] sample in
            guard let self else { return }
            self.send(.sound(sample))
            self.soundLive = true
            if let top = sample.classifications.first {
                self.soundInfo = String(format: "%@ %.0f%%", top.label, top.confidence * 100)
            } else {
                self.soundInfo = "nothing named yet"
            }
        }
        sound.onStatus = { [weak self] reason in
            guard let self else { return }
            if let reason {
                self.soundLive = false
                self.soundInfo = reason
            }
        }

        // The barometer needs no camera either, so it runs beside every mode
        // and only its own switch starts and stops it.
        air.onAir = { [weak self] sample in
            guard let self else { return }
            self.send(.air(sample))
            self.airLive = true
            self.airInfo = String(format: "%.2f kPa · %+.2f m", sample.pressure, sample.altitude)
        }
        air.onStatus = { [weak self] reason in
            guard let self else { return }
            if let reason {
                self.airLive = false
                self.airInfo = reason
            }
        }

        // Every ARKit session estimates the light, so they all report to the same
        // handler and a mode switch never interrupts it. Selfie runs no ARKit
        // session and reports none.
        let reporters: [any LightReporting] = [ar, face, depth, seg, room, hands, text,
                                               markers, wand, attention, flow]
        for reporter in reporters {
            // Every frame of every one of these modes: where the camera stood
            // and what its lens was, to the cable, and the frame itself to a
            // recording.
            reporter.lightSampler.onFrame = { [weak self] frame in
                self?.frameArrived(frame)
            }
            reporter.lightSampler.onLight = { [weak self] sample in
                guard let self else { return }
                self.send(.light(sample))
                self.lightLive = true
                self.lightInfo = String(format: "%.0f lm · %.0f K",
                                        sample.ambientIntensity, sample.colorTemperature)
                if sample.hasDirection { self.lightInfo += " · with direction" }
            }
            // A session that failed delivers nothing more. The mode's own
            // sentence says why, on the screen and to a sketch on the cable,
            // and a recording being written ends with the same reason.
            reporter.lightSampler.onFailure = { [weak self] reason in
                guard let self else { return }
                if self.cameraFailure == nil { self.statusBeforeFailure = self.status }
                self.cameraFailure = reason
                self.status = reason
                self.sendState(force: true)
                self.recorder.cameraFailed(reason)
            }
        }

        recorder.onChange = { [weak self] in
            guard let self else { return }
            self.recording = self.recorder.isRecording
            self.recordingInfo = self.recorder.info
        }

        applyMode()
        hearing = UserDefaults.standard.bool(forKey: Self.hearingKey)
        reading = UserDefaults.standard.bool(forKey: Self.airKey)
    }

    // MARK: Sending and recording

    /// One message to both places it can go: the cable, when a Mac is on it,
    /// and the recording, when one is being written.
    private func send(_ message: PhoneMessage) {
        server?.send(PhoneWire.encode(message))
        recorder.record(message)
    }

    /// One frame of whichever ARKit session is running. The camera's record
    /// goes to the cable here; the recorder takes the frame's picture with the
    /// same record, and writes both or neither.
    private func frameArrived(_ frame: ARFrame) {
        // A frame after a failure is a session that came back: the mode's own
        // sentence returns.
        if cameraFailure != nil {
            cameraFailure = nil
            status = statusBeforeFailure
            sendState(force: true)
        }
        let size = frame.camera.imageResolution
        let sample = PhoneCameraSample(frame, index: cameraFrames, quarterTurnsCW: captureQuarterTurns())
        cameraFrames &+= 1
        if clientCount > 0 { server?.send(PhoneWire.encode(.camera(sample))) }
        // The picture, as video, to a sketch that reads it. A frame the cable
        // cannot take is skipped there before it is compressed.
        cameraVideo?.sender.frame(frame.capturedImage, camera: sample)
        reportCameraVideo(at: frame.timestamp, size: size)
        recorder.record(picture: frame.capturedImage, camera: sample)
    }

    /// Say on the screen, a few times a second, what is going to the Mac.
    private func reportCameraVideo(at time: TimeInterval, size: CGSize) {
        guard let sender = cameraVideo?.sender, time - cameraVideoReported >= 0.25 else { return }
        cameraVideoReported = time
        guard sender.hasClient else {
            if !cameraVideoInfo.isEmpty { cameraVideoInfo = "" }
            return
        }
        var parts = ["\(Int(size.width))×\(Int(size.height))", "\(sender.sentCount) sent"]
        if sender.skippedCount > 0 { parts.append("\(sender.skippedCount) skipped") }
        if sender.lostCount > 0 { parts.append("\(sender.lostCount) lost") }
        cameraVideoInfo = parts.joined(separator: " · ")
    }

    /// Whether the mode the phone is in can be recorded: it has to run a camera
    /// through ARKit, since the recording is that camera's video and where the
    /// camera stood.
    var canRecord: Bool {
        switch mode {
        case .selfie, .touch, .sketch: return false
        default: return supports(mode) || mode == .room
        }
    }

    /// Start a recording, or close the one being written.
    func toggleRecording() {
        if recorder.isRecording {
            recorder.stop()
            return
        }
        guard canRecord else { return }
        recorder.start(mode: mode, quarterTurnsCW: captureQuarterTurns())
        // What the Mac learns once, on connecting, a recording has to be told
        // at its start: the mode, and the room built so far.
        sendState(force: true)
        if mode == .room { room.resend() }
    }

    /// Close the recording being written, if there is one. A mode switch calls
    /// it, since a new mode is a new session with a new origin, and so does the
    /// app leaving the screen, since the camera stops there.
    func stopRecording() {
        if recorder.isRecording { recorder.stop() }
    }

    /// Switch the active camera/tracker. Only one ARKit session runs at a time, so
    /// the other is paused first; device motion keeps streaming across the switch.
    func setMode(_ newMode: CaptureMode) {
        guard newMode != mode else { return }
        stopRecording()
        if newMode == .sketch { modeBeforeSketch = mode }
        mode = newMode
        applyMode()
    }

    /// Leave the sketch's full screen. In Sketch mode that is back to the mode
    /// the phone was in before it. Over a camera mode the mode keeps running and
    /// the picture is put away, until `bringSketchBack()` or a new sketch.
    func leaveSketch() {
        sketchIsPutAway = true
        if mode == .sketch {
            setMode(modeBeforeSketch == .sketch ? .touch : modeBeforeSketch)
        } else {
            screenChanged()
        }
    }

    /// Give the screen back to the sketch that is sending its frames.
    func bringSketchBack() {
        sketchIsPutAway = false
        screenChanged()
    }

    /// A sketch began sending its frames, or the last one stopped.
    private func sketchOnTheCable(_ present: Bool) {
        guard present != sketchIsOnTheCable else { return }
        sketchIsOnTheCable = present
        // Putting a picture away is about the sketch that was sending it.
        if !present { sketchIsPutAway = false }
        screenChanged()
    }

    /// The screen may have changed hands between the mode's own controls and
    /// the sketch's picture: the pad under the picture follows, a picture put
    /// away is forgotten so the next one starts at a keyframe, and the Mac is
    /// told, since it sends frames only while the screen is the sketch's.
    private func screenChanged() {
        if showsSketch {
            touch.start()
        } else {
            screen.end()
            if mode != .touch { touch.stop() }
        }
        sendState()
    }

    // MARK: What the Mac asks for

    /// Take one request from a connected sketch.
    ///
    /// A mode request moves the app as if somebody had tapped the chip, and a tap
    /// afterwards moves it back: whoever acted last wins, which is what lets a
    /// person take over a running piece. A library is assembled by the shared
    /// inbox and handed to the marker streamer when it is complete, so a cable
    /// pulled halfway through a declaration leaves the phone looking for what it
    /// was looking for before.
    func apply(_ request: PhoneRequest) {
        if case .mode(let wanted) = request {
            setMode(wanted)
            // Say so even when it changed nothing, so a sketch asking for the mode
            // the phone is already in still hears an answer.
            sendState(force: true)
            return
        }
        guard let library = inbox.apply(request) else { return }
        markers.use(library)
        // A sketch that declared pictures means them for Markers mode, but it is
        // the mode request that switches; reading the library here means the set
        // is ready whichever order the two arrive in.
        sendState()
    }

    /// Say what the phone is doing, if it has changed since the last time (or
    /// always, when `force`). The answer is the only way a sketch learns that a
    /// picture it sent was refused, so it carries the library notes with it.
    private func sendState(force: Bool = false) {
        let state = PhoneStateSample(timestamp: ProcessInfo.processInfo.systemUptime,
                                     mode: mode, isSupported: supports(mode),
                                     referenceCount: markerReferences.count,
                                     referencesAreDeclared: markersAreDeclared,
                                     status: status, notes: markerNotes, showsSketch: showsSketch)
        // The clock moves on every call, so hold it level to ask the real question:
        // has anything the sketch cares about changed since the last answer?
        var probe = state
        probe.timestamp = lastState?.timestamp ?? -1
        guard force || probe != lastState else { return }
        lastState = state
        send(.state(state))
    }

    /// Whether this device can do a mode's headline sensor. Room reports the
    /// surface, since its flat planes arrive on any phone; the status sentence
    /// carries that nuance for the screen.
    private func supports(_ mode: CaptureMode) -> Bool {
        switch mode {
        case .body: return bodySupported
        case .face: return faceSupported
        case .world: return depthSupported
        case .segment: return segSupported
        case .selfie: return selfieSupported
        case .room: return meshSupported
        case .hands, .text, .markers, .wand, .attention, .flow, .touch, .sketch: return true
        }
    }

    private func applyMode() {
        // Only one camera session at a time, so every switch stops them all and then
        // starts the one it wants. One list, so a new mode can never forget one.
        stopAllSessions()
        // A new mode is a new session: the last one's failure is over, and the
        // light it read is not this one's to open a recording with.
        cameraFailure = nil
        recorder.forgetLight()
        switch mode {
        case .body:
            ar.start()
            status = bodySupported ? "Streaming body" : "This device doesn't support body tracking"
        case .face:
            face.start()
            status = faceSupported ? "Streaming face" : "This device doesn't support face tracking"
        case .world:
            depth.start()
            status = depthSupported ? "Streaming depth" : "This device has no LiDAR for depth"
        case .segment:
            seg.start()
            status = segSupported ? "Streaming segmentation" : "This device doesn't support person segmentation"
        case .selfie:
            selfie.start()
            status = selfieSupported
                ? "Streaming the front-camera person matte, mirrored like the preview"
                : "This device has no front camera"
        case .hands:
            handsTracked = false
            handsInfo = ""
            hands.start()
            status = handsLift
                ? "Streaming hand pose, lifted to 3D through the LiDAR depth"
                : "Streaming hand pose in 2D (this device has no LiDAR to lift it)"
        case .text:
            textTracked = false
            textInfo = ""
            text.start()
            status = textLift
                ? "Streaming the readable text, lifted to 3D through the LiDAR depth"
                : "Streaming the readable text in 2D (this device has no LiDAR to lift it)"
        case .markers:
            markersFound = false
            markerInfo = ""
            markers.start()
            status = "Looking for the pictures and objects in the app's own folder"
        case .wand:
            wandTracked = false
            wandInfo = ""
            wand.start()
            status = "Point the back of the phone at the sketch, and press the pad below"
        case .attention:
            attentionLive = false
            attentionInfo = ""
            attention.start()
            status = attentionLift
                ? "Streaming where the picture draws the eye, regions lifted to 3D through the LiDAR depth"
                : "Streaming where the picture draws the eye (this device has no LiDAR to lift the regions)"
        case .flow:
            flowLive = false
            flowInfo = ""
            flow.start()
            status = "Streaming how the picture is moving, measured between consecutive frames"
        case .touch:
            touchLive = false
            touchInfo = ""
            touch.start()
            status = "Play the pad below. No camera runs in this mode"
        case .sketch:
            touchLive = false
            touchInfo = ""
            touch.start()
            status = "Showing the sketch the Mac is running. No camera runs in this mode"
        case .room:
            // A fresh session rebuilds the room from nothing, so the Mac's own count
            // starts again with it.
            meshBlocksSent = 0
            meshBlocksSkipped = 0
            meshInfo = ""
            planesSent = 0
            livePlanes.removeAll()
            planeInfo = ""
            room.start()
            status = meshSupported
                ? "Streaming the room surface and its flat planes"
                : "Streaming flat planes (this device has no LiDAR to build a surface)"
        }
        // A sketch that is being shown keeps the screen through a change of mode,
        // and its fingers with it.
        if showsSketch { touch.start() }
        // Every path above lands here, so a tap on the phone and a request from the
        // Mac both report the same way.
        sendState()
    }

    /// Read the reference folder again, so a picture dropped in over the cable while
    /// the app is running is looked for without a restart.
    func reloadMarkers() {
        guard mode == .markers else { return }
        markers.reload()
    }

    /// Stop every camera session, and the touch pad with them. Safe on one that
    /// never started, so a mode switch calls it unconditionally.
    private func stopAllSessions() {
        ar.stop(); face.stop(); depth.stop(); seg.stop(); selfie.stop()
        room.stop(); hands.stop(); text.stop(); markers.stop(); wand.stop()
        attention.stop(); flow.stop(); touch.stop()
        // A picture that is no longer shown is forgotten; coming back to it
        // starts again from the Mac's next keyframe. One that stays up through
        // the change of mode (the viewfinder) is left alone.
        if !showsSketch { screen.end() }
    }

    /// Name the strongest-firing blendshape, for the status readout.
    private static func describe(_ blendShapes: [Float]) -> String {
        var best = -1, bestValue: Float = 0.15        // ignore near-neutral noise
        for (i, v) in blendShapes.enumerated() where v > bestValue { best = i; bestValue = v }
        guard best >= 0, let shape = PhoneBlendShape(rawValue: UInt8(best)) else { return "neutral" }
        return String(format: "%@ %.0f%%", "\(shape)", bestValue * 100)
    }
}

struct ContentView: View {
    @State private var streamer = SensorStreamer()
    @Environment(\.scenePhase) private var scenePhase
    /// Compact when the phone is held sideways, which is when the one column
    /// no longer fits the screen.
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The mode tapped while a recording is being written, held until the
    /// question it raises is answered.
    @State private var modeAskedFor: CaptureMode?

    /// Whether the thumb is on the wand pad, kept here because the gesture reports
    /// a change rather than a landing, and the first change after a release is what
    /// counts as a press.
    @State private var padPressed = false
    /// Where the thumb sits on the pad, in the pad's own points, for the marker.
    @State private var padPoint: CGPoint = .zero

    private var connected: Bool { streamer.clientCount > 0 }

    var body: some View {
        Group {
            if streamer.showsSketch {
                SketchScreenView(screen: streamer.screen, touch: streamer.touch,
                                 record: viewfinderRecord) {
                    streamer.leaveSketch()
                }
            } else {
                modes
            }
        }
        .onAppear { streamer.start() }
        .onChange(of: scenePhase) { _, phase in
            // The camera stops when the app leaves the screen, so the
            // recording closes there rather than holding a frozen frame.
            if phase != .active { streamer.stopRecording() }
        }
    }

    /// Everything but the sketch's full screen: the title, the modes, the status.
    ///
    /// The phone is held either way, since a recording keeps the hold it began
    /// in and the phone may be turned before it is stopped. Upright the screen
    /// is one column. Sideways that column is taller than the screen, so it
    /// scrolls, and what a hand has to reach stands beside it: the pads and
    /// Record.
    private var modes: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if verticalSizeClass == .compact { wide } else { tall }
        }
        .alert("Stop the recording?", isPresented: asksBeforeSwitching, presenting: modeAskedFor) { mode in
            Button("Keep recording", role: .cancel) {}
            Button("Stop and switch to \(mode.title)") { streamer.setMode(mode) }
        } message: { _ in
            Text("Changing mode ends the recording. It is saved first.")
        }
    }

    /// Whether the question about a mode tapped during a recording is up.
    private var asksBeforeSwitching: Binding<Bool> {
        Binding(get: { modeAskedFor != nil }, set: { if !$0 { modeAskedFor = nil } })
    }

    /// A tap on a mode. Changing mode closes a recording, since a new mode is
    /// a new camera session, so while one is being written the tap asks first.
    private func pick(_ mode: CaptureMode) {
        if streamer.recording, mode != streamer.mode {
            modeAskedFor = mode
        } else {
            streamer.setMode(mode)
        }
    }

    private var showsRecord: Bool { streamer.canRecord || streamer.recording }

    /// Record over the sketch's picture: the phone as a viewfinder keeps a
    /// camera mode running under the picture, and that mode can be recorded
    /// without putting the picture away. Sketch mode runs no camera, so it
    /// shows none.
    private var viewfinderRecord: ViewfinderRecord? {
        guard streamer.mode != .sketch, showsRecord else { return nil }
        return ViewfinderRecord(isRecording: streamer.recording, info: streamer.recordingInfo) {
            streamer.toggleRecording()
        }
    }

    /// Whether a sketch is sending its frames and its picture was put away, so
    /// there is something to bring back.
    private var showsSketchButton: Bool { streamer.sketchIsOnTheCable && streamer.sketchIsPutAway }

    /// Held upright: one column, centered.
    private var tall: some View {
        VStack(spacing: 28) {
            Spacer()
            readout
            if streamer.mode == .wand { wandPad }
            if streamer.mode == .touch { touchPad }
            if showsSketchButton { sketchButton }
            if showsRecord { recordButton }
            statusLine
            Spacer()
            Text("Connect the cable and run a sketch on the Mac")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.3))
                .padding(.bottom, 12)
        }
    }

    /// Held sideways: the readout scrolls on the left, and the pads and Record
    /// stay put on the right. The pads are kept out of the scrolling column on
    /// purpose, since a scrolling view holds a touch back before passing it on.
    private var wide: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    readout
                    statusLine
                }
                .padding(.vertical, 20)
            }
            if streamer.mode == .wand || streamer.mode == .touch || showsRecord || showsSketchButton {
                VStack(spacing: 14) {
                    if streamer.mode == .wand { wandPad }
                    if streamer.mode == .touch { touchPad }
                    if showsSketchButton { sketchButton }
                    if showsRecord {
                        recordButton
                        // The Record row may have scrolled away, so the count
                        // is repeated under the button.
                        Text(streamer.recordingInfo)
                            .font(.system(.footnote, design: .rounded))
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }
                }
                .frame(width: 300)
                .padding(.vertical, 20)
            }
        }
    }

    private var statusLine: some View {
        Text(streamer.status)
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.4))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 32)
    }

    /// The title, the lamp, the modes, and the status rows, in the order they
    /// stand in either hold.
    @ViewBuilder private var readout: some View {
        // Title
        VStack(spacing: 6) {
            Text("OLLIN")
                .font(.system(size: 44, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
            Text("CAPTURE")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .tracking(8)
                .foregroundStyle(.white.opacity(0.55))
        }

        // Connection lamp
        HStack(spacing: 10) {
            Circle()
                .fill(connected ? Color.red : Color.gray)
                .frame(width: 14, height: 14)
                .shadow(color: connected ? .red : .clear, radius: 8)
            Text(connected ? "ON AIR · Mac connected" : "READY · waiting for the Mac")
                .font(.system(.headline, design: .rounded))
                .foregroundStyle(.white.opacity(0.9))
        }

        // Capture mode: one camera session at a time (rear: body/world/
        // segment/room/hands/text/markers/wand/attention/flow, front:
        // face/selfie), so the modes are mutually exclusive; Touch runs no
        // camera at all, and neither does Sketch. Fourteen modes are too many
        // for a segmented control, so they wrap as five rows of chips.
        VStack(spacing: 8) {
            modeRow([.body, .face, .world])
            modeRow([.segment, .selfie, .room])
            modeRow([.hands, .text, .markers])
            modeRow([.wand, .attention, .flow])
            modeRow([.touch, .sketch], padTo: 3)
            // Hearing and the air are switches rather than modes: neither
            // needs a camera, so both run beside whichever mode is on.
            // Drawn as chips so they sit with the others, but they toggle
            // rather than select.
            switchRow
        }
        .padding(.horizontal, 28)

        // Status rows
        VStack(alignment: .leading, spacing: 12) {
            switch streamer.mode {
            case .body:
                row("Body", streamer.bodySupported
                    ? (streamer.bodyTracked ? "tracking · \(streamer.jointCount) joints" : "searching…")
                    : "unsupported on this device",
                    ok: streamer.bodyTracked)
            case .face:
                row("Face", streamer.faceSupported
                    ? (streamer.faceTracked ? "tracking · \(streamer.topExpression)" : "searching…")
                    : "unsupported on this device",
                    ok: streamer.faceTracked)
            case .world:
                row("Depth", streamer.depthSupported
                    ? (streamer.depthTracked ? "streaming · \(streamer.depthInfo)" : "starting…")
                    : "needs LiDAR (Pro)",
                    ok: streamer.depthTracked)
            case .segment:
                row("Person", streamer.segSupported
                    ? (streamer.segTracked ? "streaming · \(streamer.segInfo)" : "starting…")
                    : "needs A12+ for segmentation",
                    ok: streamer.segTracked)
            case .selfie:
                row("Person", streamer.selfieSupported
                    ? (streamer.selfieInfo.isEmpty ? "starting…"
                       : "streaming · \(streamer.selfieInfo)\(streamer.selfiePresent ? "" : " · nobody in view")")
                    : "no front camera",
                    ok: streamer.selfiePresent)
            case .hands:
                row("Hands", streamer.handsInfo.isEmpty
                    ? "looking for hands…"
                    : "streaming · \(streamer.handsInfo)",
                    ok: streamer.handsTracked)
            case .text:
                row("Text", streamer.textInfo.isEmpty
                    ? "looking for readable text…"
                    : "streaming · \(streamer.textInfo)",
                    ok: streamer.textTracked)
            case .markers:
                row("Markers", streamer.markerInfo.isEmpty
                    ? "reading the folder…"
                    : streamer.markerInfo,
                    ok: streamer.markersFound)
                markerLibrary
            case .wand:
                row("Wand", streamer.wandInfo.isEmpty
                    ? "looking around the room…"
                    : streamer.wandInfo,
                    ok: streamer.wandTracked)
            case .attention:
                row("Attention", streamer.attentionInfo.isEmpty
                    ? "mapping the picture…"
                    : "streaming · \(streamer.attentionInfo)",
                    ok: streamer.attentionLive)
            case .flow:
                row("Flow", streamer.flowInfo.isEmpty
                    ? "measuring the first pair…"
                    : "streaming · \(streamer.flowInfo)",
                    ok: streamer.flowLive)
            case .touch:
                row("Touch", streamer.touchInfo.isEmpty
                    ? "waiting for a finger…"
                    : streamer.touchInfo,
                    ok: streamer.touchLive)
            case .sketch:
                // Drawn full screen instead; this row is never on screen.
                row("Sketch", "showing", ok: true)
            case .room:
                row("Surface", streamer.meshSupported
                    ? (streamer.meshInfo.isEmpty ? "walk around to build it…" : "streaming · \(streamer.meshInfo)")
                    : "needs LiDAR (Pro)",
                    ok: streamer.meshTracked)
                row("Planes", streamer.planeInfo.isEmpty
                    ? "looking for flat surfaces…" : "streaming · \(streamer.planeInfo)",
                    ok: !streamer.planeInfo.isEmpty)
            }
            row("Sound", streamer.hearing
                ? (streamer.soundInfo.isEmpty ? "listening…" : streamer.soundInfo)
                : "off · tap Hear",
                ok: streamer.hearing && streamer.soundLive)
            row("Air", streamer.reading
                ? (streamer.airInfo.isEmpty ? "reading…" : streamer.airInfo)
                : (streamer.airSupported ? "off · tap Air" : "no barometer"),
                ok: streamer.reading && streamer.airLive)
            row("Light", streamer.mode == .selfie
                ? "paused (Selfie runs no ARKit)"
                : (streamer.lightLive ? streamer.lightInfo : "measuring…"),
                ok: streamer.mode != .selfie && streamer.lightLive)
            row("Motion", streamer.motionLive
                ? String(format: "live · gravity (% .2f, % .2f, % .2f)",
                         streamer.gravity.x, streamer.gravity.y, streamer.gravity.z)
                : "starting…",
                ok: streamer.motionLive)
            row("Port", "\(PhoneWire.streamPort) · over USB", ok: connected)
            if !streamer.cameraVideoInfo.isEmpty {
                row("Picture", streamer.cameraVideoInfo, ok: true)
            }
            row("Record", streamer.recordingInfo.isEmpty
                ? (streamer.canRecord ? "ready · needs no cable" : "needs a camera mode")
                : streamer.recordingInfo,
                ok: streamer.recording, wraps: true)
        }
        .padding(20)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 28)
    }

    /// What the phone is looking for: one line per reference, what it assumed about
    /// a picture with no size in its name, and the button that reads the folder
    /// again after somebody drops a file in.
    ///
    /// A sketch on the Mac can declare the library instead, and then the screen
    /// says so: the files came down the cable, the folder is not being read, and
    /// the button would only take the library away until the sketch says it again.
    private var markerLibrary: some View {
        VStack(alignment: .leading, spacing: 8) {
            if streamer.markersAreDeclared {
                Text("The connected sketch is saying what to look for.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(streamer.markerReferences) { reference in
                row(reference.kind == .object ? "Object" : "Picture",
                    reference.kind == .object
                        ? reference.name
                        : String(format: "%@ · %.0f cm%@", reference.name,
                                 reference.width * 100, reference.statedWidth ? "" : " (assumed)"),
                    ok: true)
            }
            ForEach(streamer.markerNotes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.orange.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !streamer.markersAreDeclared {
                Button("Read the folder again") { streamer.reloadMarkers() }
                    .font(.system(.caption, design: .rounded).weight(.semibold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.vertical, 6)
                    .padding(.horizontal, 14)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
        }
    }

    /// The wand's button, and its second control. A wand is held pointing away from
    /// the person, so the screen is under the thumb and out of sight: the pad is
    /// therefore large, takes a press anywhere on it, and needs no aim. Sliding
    /// while held reports where the thumb is, which is the one extra axis a wand
    /// gets for nothing.
    private var wandPad: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color.white.opacity(padPressed ? 0.22 : 0.07))
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(Color.white.opacity(padPressed ? 0.5 : 0.15), lineWidth: 1.5)
                if padPressed {
                    Circle()
                        .fill(Color.white.opacity(0.9))
                        .frame(width: 26, height: 26)
                        .position(padPoint)
                } else {
                    Text("HOLD AND SLIDE")
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .tracking(3)
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 22))
            .gesture(
                // A minimum distance of zero makes the first change the landing, so
                // one gesture carries the press, the slide, and the release.
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        padPoint = value.location
                        let point = Self.padPoint(value.location, in: size)
                        if padPressed {
                            streamer.wand.slide(to: point)
                        } else {
                            padPressed = true
                            streamer.wand.press(at: point)
                        }
                    }
                    .onEnded { _ in
                        padPressed = false
                        streamer.wand.release()
                    }
            )
        }
        .frame(height: 170)
        .padding(.horizontal, 28)
    }

    /// Where a touch sits on the pad, as -1 to 1 across and -1 to 1 up, the middle
    /// at zero. The screen measures down and the wire carries up, so the y is
    /// turned over here.
    private static func padPoint(_ location: CGPoint, in size: CGSize) -> SIMD2<Float> {
        guard size.width > 0, size.height > 0 else { return .zero }
        let x = min(max(Float(location.x / size.width) * 2 - 1, -1), 1)
        let y = min(max(1 - Float(location.y / size.height) * 2, -1), 1)
        return SIMD2<Float>(x, y)
    }

    /// The pad in Touch mode: the screen under the modes, taking every finger at
    /// once. It is a plain UIKit view, because SwiftUI's own gestures follow one
    /// finger and this mode is about all of them. A mark is drawn under each one
    /// so the person can see the phone is answering, sized by how wide the
    /// contact is, which is the axis every iPhone reports.
    private var touchPad: some View {
        GeometryReader { geometry in
            ZStack {
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color.white.opacity(streamer.touch.marks.isEmpty ? 0.07 : 0.16))
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(Color.white.opacity(streamer.touch.marks.isEmpty ? 0.15 : 0.45),
                                  lineWidth: 1.5)
                if streamer.touch.marks.isEmpty {
                    Text("PLAY WITH BOTH HANDS")
                        .font(.system(.caption, design: .rounded).weight(.semibold))
                        .tracking(3)
                        .foregroundStyle(.white.opacity(0.35))
                } else {
                    ForEach(Array(streamer.touch.marks.enumerated()), id: \.offset) { _, mark in
                        Circle()
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 34, height: 34)
                            .position(x: CGFloat(mark.x + 1) * 0.5 * geometry.size.width,
                                      y: CGFloat(1 - (mark.y + 1) * 0.5) * geometry.size.height)
                    }
                }
                TouchPad(streamer: streamer.touch)
            }
        }
        .frame(minHeight: 200, maxHeight: .infinity)
        .padding(.horizontal, 28)
    }

    /// Brings back the picture of the sketch the Mac is running, after the
    /// chevron on it put it away. The mode under it never stopped.
    private var sketchButton: some View {
        Button {
            streamer.bringSketchBack()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.inset.filled")
                    .foregroundStyle(.white)
                Text("Show the sketch")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(.white)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.1), in: Capsule())
        }
        .padding(.horizontal, 28)
    }

    /// Record: a recording of everything the phone senses, with the camera's
    /// video, written to the app's own folder. It needs no cable, and it runs
    /// beside one. Changing mode closes it, after the question `pick` raises.
    private var recordButton: some View {
        Button {
            streamer.toggleRecording()
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: streamer.recording ? 4 : 9)
                    .fill(Color.red)
                    .frame(width: 18, height: 18)
                Text(streamer.recording ? "Stop" : "Record")
                    .font(.system(.headline, design: .rounded))
                    .foregroundStyle(.white)
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(streamer.recording ? 0.2 : 0.1), in: Capsule())
        }
        .padding(.horizontal, 28)
    }

    /// The two switches, in the chips' own clothes: Hear while the phone is
    /// naming what it hears, Air while it is reading the barometer. Both are lit
    /// when on and dim when closed, and the row is padded like a short mode row
    /// so the chips keep every other chip's width.
    private var switchRow: some View {
        HStack(spacing: 8) {
            Button(streamer.hearing ? "Hear · on" : "Hear") { streamer.hearing.toggle() }
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(streamer.hearing ? Color.black : Color.white.opacity(0.85))
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(streamer.hearing ? Color.white : Color.white.opacity(0.08),
                            in: Capsule())
            Button(streamer.reading ? "Air · on" : "Air") { streamer.reading.toggle() }
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(streamer.reading ? Color.black : Color.white.opacity(0.85))
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity)
                .background(streamer.reading ? Color.white : Color.white.opacity(0.08),
                            in: Capsule())
                .disabled(!streamer.airSupported)
                .opacity(streamer.airSupported ? 1 : 0.4)
            Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
        }
    }

    /// One row of mode chips: the same one-of-many choice a segmented control
    /// gives, drawn as capsules so twelve modes fit across four rows. A short row
    /// pads with empty space rather than stretching, so every chip keeps the same
    /// width down the whole list.
    private func modeRow(_ modes: [CaptureMode], padTo width: Int = 0) -> some View {
        HStack(spacing: 8) {
            ForEach(modes) { mode in
                let selected = streamer.mode == mode
                Button(mode.title) { pick(mode) }
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .foregroundStyle(selected ? Color.black : Color.white.opacity(0.85))
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(selected ? Color.white : Color.white.opacity(0.08),
                                in: Capsule())
            }
            ForEach(modes.count..<max(modes.count, width), id: \.self) { _ in
                Color.clear.frame(maxWidth: .infinity, maxHeight: 1)
            }
        }
    }

    /// One status row. A row whose value is a sentence to act on (a saved
    /// recording's name, what went wrong) passes `wraps`, so all of it shows
    /// on as many lines as it needs; the others keep to one line.
    private func row(_ label: String, _ value: String, ok: Bool, wraps: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 70, alignment: .leading)
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
                .foregroundStyle(ok ? Color.green.opacity(0.9) : .white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: wraps)
            Spacer(minLength: 0)
        }
    }
}
