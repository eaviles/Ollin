import CoreVideo
import Foundation
import VideoToolbox
import Ollin

/// Whatever starts and stops the phone's sensors for a device that reads them
/// in its own process. On a phone it is the set of readers (`PhoneSensorHub`);
/// a test hands in one that starts nothing and feeds the device itself.
@MainActor
protocol PhoneSensorDriver: AnyObject {
    /// Whether this hardware can run `mode`'s own sensor.
    func supports(_ mode: PhoneCaptureMode) -> Bool
    /// Begin: what runs beside every mode, and `mode`'s own reader when a
    /// mode has been asked for.
    func start(_ mode: PhoneCaptureMode?)
    /// Leave the mode that is running, if any, and run `mode`.
    func run(_ mode: PhoneCaptureMode)
    /// Stop everything `start` and `run` began.
    func stop()
    /// The pictures and objects to look for in Markers mode, or `nil` when the
    /// sketch has declared none.
    func look(for references: [PhoneReference]?)
}

/// The third place a device reads from: the phone's own sensors, when the
/// sketch runs on the phone.
///
/// On the cable a reading crosses two processes: a reader on the phone turns
/// what a sensor reports into one of the wire's samples, the sample is framed
/// and sent, and the Mac takes it in. Here the same readers run inside the
/// sketch's own process and hand each sample straight to the same intake, so a
/// sketch reads what it reads from the cable or from a recording, through the
/// same `PhoneDevice`.
///
/// The camera's picture needs no video here. Each frame arrives with its
/// record, the picture is kept as the camera delivered it, and it is stood
/// upright and made a texture when a sketch reads it, once per frame.
///
/// Main-actor bound: the readers report on the main thread, and the sketch
/// reads on it, so a `draw()` sees one frame's picture, camera, and readings
/// together.
@MainActor
final class PhoneOwnSensors {

    /// One frame of the camera: its record, and the picture as delivered.
    struct Frame {
        let sample: PhoneCameraSample
        /// Counts the frames taken since the device began, so a reader can tell
        /// one from the next.
        let number: Int
        /// The picture in the sensor's own orientation and format.
        let buffer: CVPixelBuffer
    }

    /// How long after the last reading the sensors still count as delivering.
    /// A session that was interrupted (the app left the screen) stops sending
    /// and says nothing, so silence is how it is told.
    static let deliversFor: TimeInterval = 1

    private let reader: PhoneStreamReader
    /// Set once, before `start()`.
    var driver: PhoneSensorDriver?

    private(set) var isStarted = false
    /// The mode the sketch asked for, or `nil` before it asks.
    private(set) var mode: PhoneCaptureMode?
    /// The newest camera frame of the session that is running.
    private(set) var newest: Frame?
    /// Why the running mode's session failed, until a frame arrives again.
    private(set) var lastError: String?

    private var frameCount = 0
    private var lastArrival: TimeInterval?
    private var references: [PhoneReference]?
    private var referenceCount = 0
    private var referencesAreDeclared = false
    private var notes: [String] = []

    private let converter = PhonePictureConverter()
    private let textures = PhonePictureTextures()
    private var cachedPicture: (number: Int, image: Image)?

    init(reader: PhoneStreamReader) {
        self.reader = reader
    }

    // MARK: Asked by the device

    func start() {
        guard !isStarted else { return }
        isStarted = true
        driver?.start(mode)
        sayState()
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        driver?.stop()
        // The picture belongs to a session that has ended, and its buffer is
        // the camera's own: nothing keeps it past the stop.
        newest = nil
        cachedPicture = nil
        lastArrival = nil
        lastError = nil
    }

    /// Run `mode`. Asking for the mode that is running does nothing, so a call
    /// left in `draw()` costs nothing.
    ///
    /// A mode is a camera session of its own, and a new session begins a new
    /// room: its origin is wherever the phone is when it starts. So what the
    /// last mode read (a surface, a block of the room, a face, the camera's
    /// own place) is forgotten here, since none of it is measured from the new
    /// origin.
    func use(_ mode: PhoneCaptureMode) {
        guard mode != self.mode else { return }
        self.mode = mode
        guard isStarted else { return }
        forgetSession()
        driver?.run(mode)
        sayState()
    }

    var hasAskedForMode: Bool { mode != nil }

    func look(for references: [PhoneReference]) {
        guard references != self.references else { return }
        self.references = references
        driver?.look(for: references)
    }

    // MARK: Handed over by the readers

    /// One reading, taken into the latest of its kind.
    func take(_ message: PhoneMessage, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isStarted else { return }
        lastArrival = now
        reader.ingest(message)
    }

    /// One frame of the camera: its record and its picture, which belong to
    /// each other because they arrive as one.
    func take(picture: CVPixelBuffer, camera sample: PhoneCameraSample,
              now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard isStarted else { return }
        lastArrival = now
        // A frame after a failure is a session that came back.
        lastError = nil
        frameCount += 1
        newest = Frame(sample: sample, number: frameCount, buffer: picture)
        reader.ingest(.camera(sample))
    }

    /// The running mode's session failed, with why as a sentence. It delivers
    /// nothing more until it is run again.
    func failed(_ reason: String) {
        guard isStarted else { return }
        lastError = reason
        sayState()
    }

    /// What Markers mode is looking for changed: how many references it holds,
    /// whether the sketch declared them, and what it could not use.
    func libraryChanged(count: Int, isDeclared: Bool, notes: [String]) {
        referenceCount = count
        referencesAreDeclared = isDeclared
        self.notes = notes
        if isStarted { sayState() }
    }

    // MARK: Read by the device

    /// Whether the sensors are delivering: something arrived within the last
    /// `deliversFor` seconds.
    func isDelivering(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard isStarted, let lastArrival else { return false }
        return now - lastArrival <= Self.deliversFor
    }

    /// Whether the hardware can run the mode the sketch asked for. True before
    /// it asks.
    var supportsMode: Bool {
        guard let mode else { return true }
        return driver?.supports(mode) ?? false
    }

    /// What to show before anything arrives.
    var waitingMessage: String {
        guard isStarted else { return "Call start() to read the phone's sensors." }
        if let lastError { return lastError }
        guard let mode else { return "Call use(_:) to choose what the phone reads." }
        guard supportsMode else { return Self.status(for: mode, isSupported: false) }
        return "Starting the phone's sensors…"
    }

    /// A frame's picture, upright, as an image. Made on the first read of a
    /// frame and kept for the rest of them, so two reads in one `draw()` wrap
    /// one texture.
    func picture(of frame: Frame) -> Image? {
        if let cached = cachedPicture, cached.number == frame.number { return cached.image }
        guard let upright = converter.upright(frame.buffer, quarterTurnsCW: Int(frame.sample.quarterTurnsCW)),
              let image = textures.image(from: upright) else { return nil }
        cachedPicture = (frame.number, image)
        return image
    }

    // MARK: The state a sketch reads back

    /// Forget what the last session read. The sketch's declarations (its mode,
    /// its references) are not readings and stay.
    private func forgetSession() {
        reader.resetForReplay()
        newest = nil
        cachedPicture = nil
        lastArrival = nil
        lastError = nil
    }

    /// Say what the phone is doing, the way the capture app answers a sketch on
    /// the cable, so `latestState` reads the same here. Nothing is said before
    /// a mode is asked for, since no mode is running.
    private func sayState() {
        guard let mode else { return }
        let supported = driver?.supports(mode) ?? false
        let state = PhoneStateSample(
            timestamp: ProcessInfo.processInfo.systemUptime, mode: mode, isSupported: supported,
            referenceCount: referenceCount, referencesAreDeclared: referencesAreDeclared,
            status: lastError ?? Self.status(for: mode, isSupported: supported),
            notes: notes, showsSketch: false)
        reader.ingest(.state(state))
    }

    /// What a mode is doing, or why this hardware cannot do it, as a sentence
    /// worth drawing.
    nonisolated static func status(for mode: PhoneCaptureMode, isSupported: Bool) -> String {
        switch mode {
        case .body:
            return isSupported ? "Following a body." : "This device cannot follow a body."
        case .face:
            return isSupported ? "Following a face." : "This device has no camera that reads a face's shape."
        case .world:
            return isSupported ? "Reading depth." : "This device has no LiDAR for depth."
        case .segment:
            return isSupported ? "Cutting people out of the picture."
                               : "This device cannot cut people out of the picture."
        case .selfie:
            return isSupported ? "Cutting people out of the front camera's picture."
                               : "This device has no front camera."
        case .room:
            // Flat surfaces arrive on any phone that tracks the room; only the
            // surface itself needs the depth sensor.
            return isSupported ? "Building the room and finding its flat surfaces."
                               : "Finding flat surfaces. This device has no LiDAR to build the room's shape."
        case .hands:
            return isSupported ? "Following hands." : "This device cannot track the room."
        case .text:
            return isSupported ? "Reading the text in view." : "This device cannot track the room."
        case .markers:
            return isSupported ? "Looking for the pictures and objects it was given."
                               : "This device cannot track the room."
        case .wand:
            return isSupported ? "Following where the phone is." : "This device cannot track the room."
        case .attention:
            return isSupported ? "Mapping where the picture draws the eye."
                               : "This device cannot track the room."
        case .flow:
            return isSupported ? "Measuring how the picture moves." : "This device cannot track the room."
        case .touch:
            return "Touch mode is the capture app's screen. A sketch on the phone reads its own touches."
        case .sketch:
            return "Sketch mode shows a Mac's sketch on the phone. This sketch is already on the phone."
        }
    }
}

/// Makes a camera's frame the picture a sketch draws: BGRA on an IOSurface,
/// upright for how the phone is held.
///
/// A camera delivers its frames in the sensor's own orientation, as a plane of
/// brightness and a plane of color, and a texture wants neither. One pass turns
/// the frame and converts it. A frame that is already upright BGRA is handed
/// back as it is.
///
/// Each picture made is a buffer from a pool that nobody else holds: a frame
/// still on its way to the screen may be reading the last one, so a buffer is
/// never written twice while anything keeps it.
final class PhonePictureConverter {
    private var turns = -1
    private var rotation: PictureTurner?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolSize = (width: 0, height: 0)

    func upright(_ source: CVPixelBuffer, quarterTurnsCW: Int) -> CVPixelBuffer? {
        let turns = ((quarterTurnsCW % 4) + 4) % 4
        if turns == 0, CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA {
            return source
        }
        let sideways = turns % 2 == 1
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        let size = (width: sideways ? h : w, height: sideways ? w : h)
        if pool == nil || poolSize != size {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &made)
            pool = made
            poolSize = size
        }
        guard let pool else { return nil }
        var made: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess,
              let destination = made else { return nil }

        if turns == 0 {
            if transfer == nil {
                var session: VTPixelTransferSession?
                guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr
                else { return nil }
                transfer = session
            }
            guard let transfer,
                  VTPixelTransferSessionTransferImage(transfer, from: source, to: destination) == noErr
            else { return nil }
        } else {
            if rotation == nil || self.turns != turns {
                rotation = PictureTurner(quarterTurnsCW: turns)
                self.turns = turns
            }
            guard let rotation,
                  VTPixelRotationSessionRotateImage(rotation.session, source, destination) == noErr
            else { return nil }
        }
        return destination
    }

    deinit {
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }
}
