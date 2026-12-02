#if os(iOS) && !targetEnvironment(macCatalyst)

import ARKit
import Foundation

/// The phone's own sensors, run for a sketch that is on the phone.
///
/// These are the readers the capture app runs (`Sensors/`, compiled into both),
/// one per sensor: each turns what ARKit, Vision, or Core Motion reports into
/// one of the wire's samples. The capture app frames a sample and sends it up
/// the cable. Here it is handed to the device in the same process, so the
/// sketch reads it through the `PhoneDevice` it reads the cable through.
///
/// One camera session runs at a time, so a mode stops whatever ran before it.
/// The phone's motion needs no camera and runs beside every mode. Two things
/// the capture app has are left out, because each belongs to that app's own
/// screen: Touch mode, whose pad is the app's, and the pad under the thumb in
/// Wand mode, so a wand here reports where the phone is and never a press. The
/// microphone's classifier and the barometer are left out as well: each asks a
/// permission of its own, which wants a call the sketch makes.
///
/// Main-actor bound: every reader reports on the main thread.
@MainActor
final class PhoneSensorHub: PhoneSensorDriver {

    private weak var intake: PhoneOwnSensors?

    private let body = ARStreamer()
    private let face = FaceStreamer()
    private let depth = DepthStreamer()
    private let segment = SegmentationStreamer()
    private let selfie = SelfieStreamer()
    private let room = RoomStreamer()
    private let hands = HandStreamer()
    private let text = TextStreamer()
    private let markers = MarkerStreamer()
    private let wand = WandStreamer()
    private let attention = SaliencyStreamer()
    private let flow = FlowStreamer()
    private let motion = MotionStreamer()

    /// The camera's frames since this device began, counted for its records.
    private var cameraFrames: UInt32 = 0

    init(feeding intake: PhoneOwnSensors) {
        self.intake = intake

        motion.onSample = { [weak intake] sample in intake?.take(.motion(sample)) }
        body.onBodies = { [weak intake] samples in intake?.take(.pose(samples)) }
        face.onFaces = { [weak intake] samples in intake?.take(.face(samples)) }
        depth.onDepth = { [weak intake] sample in intake?.take(.depth(sample)) }
        segment.onSegmentation = { [weak intake] sample in intake?.take(.segmentation(sample)) }
        // The front camera's matte is the same kind as the rear camera's, as it
        // is on the cable: a sketch reads whichever mode runs the same way.
        selfie.onSegmentation = { [weak intake] sample in intake?.take(.segmentation(sample)) }
        room.onChunk = { [weak intake] sample in intake?.take(.sceneMesh(sample)) }
        room.onPlane = { [weak intake] sample in intake?.take(.plane(sample)) }
        hands.onHands = { [weak intake] samples in intake?.take(.hands(samples)) }
        text.onTexts = { [weak intake] samples in intake?.take(.texts(samples)) }
        markers.onMarkers = { [weak intake] samples in intake?.take(.markers(samples)) }
        wand.onWand = { [weak intake] sample in intake?.take(.wand(sample)) }
        attention.onSaliency = { [weak intake] sample in intake?.take(.saliency(sample)) }
        flow.onFlow = { [weak intake] sample in intake?.take(.flow(sample)) }

        markers.onLibrary = { [weak intake] library in
            intake?.libraryChanged(count: library.references.count, isDeclared: library.isDeclared,
                                   notes: library.notes)
        }

        // Every mode that runs an ARKit session reports each of its frames, the
        // room's light, and a failure through the same object, so all of them
        // are wired alike and a change of mode interrupts none of it.
        let reporters: [any LightReporting] = [body, face, depth, segment, room, hands, text,
                                               markers, wand, attention, flow]
        for reporter in reporters {
            reporter.lightSampler.onFrame = { [weak self] frame in self?.frameArrived(frame) }
            reporter.lightSampler.onLight = { [weak intake] sample in intake?.take(.light(sample)) }
            reporter.lightSampler.onFailure = { [weak intake] reason in intake?.failed(reason) }
        }
    }

    /// One frame of whichever session is running: the camera's record and the
    /// picture it belongs to, handed over as one.
    private func frameArrived(_ frame: ARFrame) {
        let sample = PhoneCameraSample(frame, index: cameraFrames, quarterTurnsCW: captureQuarterTurns())
        cameraFrames &+= 1
        intake?.take(picture: frame.capturedImage, camera: sample)
    }

    // MARK: PhoneSensorDriver

    /// Whether this hardware can run a mode. The answers are the ones the
    /// capture app gives a sketch on the cable, so `latestState` reads the same
    /// in both places: Room answers for the surface it builds, though its flat
    /// surfaces arrive on any phone that tracks the room, and the modes that
    /// need only a tracked rear camera answer for that.
    func supports(_ mode: PhoneCaptureMode) -> Bool {
        switch mode {
        case .body: return ARBodyTrackingConfiguration.isSupported
        case .face: return ARFaceTrackingConfiguration.isSupported
        case .world: return ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        case .segment: return ARWorldTrackingConfiguration.supportsFrameSemantics(.personSegmentation)
        case .selfie: return SelfieStreamer.hasFrontCamera
        case .room: return ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        case .hands, .text, .markers, .wand, .attention, .flow:
            return ARWorldTrackingConfiguration.isSupported
        case .touch, .sketch: return false
        }
    }

    func start(_ mode: PhoneCaptureMode?) {
        motion.start()
        if let mode { run(mode) }
    }

    func run(_ mode: PhoneCaptureMode) {
        // One camera session at a time: every reader is stopped, then the one
        // the mode wants is started. Stopping one that never ran does nothing.
        stopSessions()
        switch mode {
        case .body: body.start()
        case .face: face.start()
        case .world: depth.start()
        case .segment: segment.start()
        case .selfie: selfie.start()
        case .room: room.start()
        case .hands: hands.start()
        case .text: text.start()
        case .markers: markers.start()
        case .wand: wand.start()
        case .attention: attention.start()
        case .flow: flow.start()
        case .touch, .sketch: break      // the capture app's own screen; nothing to run here
        }
    }

    func stop() {
        stopSessions()
        motion.stop()
    }

    func look(for references: [PhoneReference]?) {
        markers.use(references)
    }

    private func stopSessions() {
        body.stop(); face.stop(); depth.stop(); segment.stop(); selfie.stop()
        room.stop(); hands.stop(); text.stop(); markers.stop(); wand.stop()
        attention.stop(); flow.stop()
    }
}

#endif
