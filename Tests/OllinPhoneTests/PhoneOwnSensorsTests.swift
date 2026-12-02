import Testing
import CoreGraphics
import CoreVideo
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// Stands in for the phone's readers: it starts no sensor, answers for the
/// hardware as a test tells it to, and writes down what it was asked.
@MainActor
private final class StandInDriver: PhoneSensorDriver {
    var supported = Set(PhoneCaptureMode.allCases).subtracting([.touch, .sketch])
    var log: [String] = []

    func supports(_ mode: PhoneCaptureMode) -> Bool { supported.contains(mode) }
    func start(_ mode: PhoneCaptureMode?) { log.append("start \(mode?.title ?? "nothing")") }
    func run(_ mode: PhoneCaptureMode) { log.append("run \(mode.title)") }
    func stop() { log.append("stop") }
    func look(for references: [PhoneReference]?) { log.append("look for \(references?.count ?? -1)") }
}

/// Draws the room a device shows the way a sketch does, and writes down where
/// each marked point of the room falls on the canvas.
private final class RoomProbe: Sketch {
    var device: PhoneDevice?
    var canvas = (width: 240, height: 320)
    var seenTime: Double?
    var pins: [Vector2?] = []

    convenience init(reading device: PhoneDevice, width: Int, height: Int) {
        self.init()
        self.device = device
        canvas = (width, height)
    }

    override var canvasSize: CanvasSize { .size(canvas.width, canvas.height) }

    override func setup() { device?.start() }

    override func draw() {
        background(.black)
        guard let view = device?.latestCamera else {
            seenTime = nil
            return
        }
        drawPhonePicture(view)
        camera(view)
        seenTime = view.timestamp
        pins = SyntheticRoom.marks.map { project($0.point) }
    }
}

/// A picture's pixels, top row first, four bytes each, as a buffer holds them.
private func bytes(of buffer: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { return [] }
    var out: [UInt8] = []
    out.reserveCapacity(width * height * 4)
    for row in 0..<height {
        let start = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
        out.append(contentsOf: UnsafeBufferPointer(start: start, count: width * 4))
    }
    return out
}

/// A rendered frame's pixels as eight-bit RGBA, top row first.
private func bytes(of image: CGImage) -> [UInt8] {
    var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: &buffer, width: image.width, height: image.height,
                                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return [] }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return buffer
}

/// A frame in the form a phone's camera delivers one: a plane of brightness
/// and a half-size plane of color, full range, with the four quarters of the
/// picture each a flat color (top left, top right, bottom left, bottom right).
private func cameraFrame(width: Int, height: Int,
                         quarters: [(r: Double, g: Double, b: Double)]) -> CVPixelBuffer? {
    let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
    var made: CVPixelBuffer?
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                              attributes as CFDictionary, &made) == kCVReturnSuccess,
          let buffer = made else { return nil }
    // The matrix a phone's camera tags its frames with, written out so the
    // numbers below and the tag agree.
    func luma(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.299 * c.r + 0.587 * c.g + 0.114 * c.b }
    func quarter(_ x: Int, _ y: Int, of w: Int, _ h: Int) -> (r: Double, g: Double, b: Double) {
        quarters[(y < h / 2 ? 0 : 2) + (x < w / 2 ? 0 : 1)]
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
          let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
    let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    for y in 0..<height {
        let row = lumaBase.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width { row[x] = UInt8(luma(quarter(x, y, of: width, height)).rounded()) }
    }
    for y in 0..<(height / 2) {
        let row = chromaBase.advanced(by: y * chromaStride).assumingMemoryBound(to: UInt8.self)
        for x in 0..<(width / 2) {
            let c = quarter(x * 2, y * 2, of: width, height)
            let yValue = luma(c)
            row[x * 2] = UInt8((128 + (c.b - yValue) * 0.564).rounded())
            row[x * 2 + 1] = UInt8((128 + (c.r - yValue) * 0.713).rounded())
        }
    }
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                          .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                          .shouldPropagate)
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    return buffer
}

/// The third place a device reads from, the phone's own sensors, proved on the
/// Mac: the readers themselves need a phone, so a stand-in hands the device
/// what they would, and the device has to read it the way it reads a recording
/// and the cable.
///
/// It renders and it decodes video with the media engine, so it lives inside
/// `PhoneMediaTests` and runs in the device phase with the suites beside it.
extension PhoneMediaTests {
@MainActor
@Suite struct PhoneOwnSensorsTests {

    private func ownDevice(_ mode: PhoneCaptureMode? = .room)
        -> (device: PhoneDevice, sensors: PhoneOwnSensors, driver: StandInDriver) {
        let driver = StandInDriver()
        let device = PhoneDevice(sensing: driver)
        if let mode { device.use(mode) }
        return (device, device.ownSensors!, driver)
    }

    private func frameSample(at time: Double, index: UInt32 = 0, turns: UInt8 = 0) -> PhoneCameraSample {
        PhoneCameraSample(isTracked: true, timestamp: time, frameIndex: index, imageWidth: 64, imageHeight: 48,
                          fx: 60, fy: 60, cx: 32, cy: 24, transform: matrix_identity_float4x4,
                          quarterTurnsCW: turns)
    }

    private func plainFrame() throws -> CVPixelBuffer {
        let gray = (r: 128.0, g: 128.0, b: 128.0)
        return try #require(cameraFrame(width: 64, height: 48, quarters: [gray, gray, gray, gray]))
    }

    // MARK: One sketch, three places

    /// The same frames, handed to a device that plays them from a recording,
    /// one fed as the cable feeds it, and one fed as the phone's own readers
    /// feed it, read the same on every frame: where the camera stood and its
    /// lens, the room's surfaces, and its light. The picture the in-process
    /// device stands upright is the recording's own upright picture, byte for
    /// byte.
    @Test func theSameFramesReadTheSameInAllThreePlaces() async throws {
        let turns: UInt8 = 1
        let made = try await SyntheticRecording.write(
            named: "own-three-places", width: 240, height: 320, frames: 8, quarterTurnsCW: turns,
            mode: .room,
            also: { frame, time in
                var extra: [PhoneMessage] = [
                    .light(PhoneLightSample(timestamp: time, ambientIntensity: 800 + Float(frame) * 25,
                                            colorTemperature: 5200)),
                ]
                if frame == 2 { extra += SyntheticRecording.surfaces(at: time) }
                return extra
            })
        defer { made.remove() }

        let recording = try PhoneRecording(path: made.folder.path)
        let recorded = PhoneDevice(playing: recording)
        recorded.start()
        recording.pause()
        let cabled = PhoneDevice(cameraConnect: { _ in throw CancellationError() })
        let own = ownDevice(.room)
        own.device.start()
        // The recording's own video, opened again, for the frames a camera
        // would deliver: each as the sensor had it, before any turn.
        let video = try #require(PhoneRecordingVideo(
            url: made.folder.appendingPathComponent(PhoneRecordingFile.videoName),
            quarterTurnsCW: Int(turns)))
        let converter = PhonePictureConverter()

        var fedThrough = 0
        var sawSurfaces = false
        for frame in 0..<recording.frameCount {
            recording.seek(toFrame: frame)
            recorded.advance(to: Double(frame))

            let end = recording.entryEnd(forFrame: frame)
            for index in recording.entriesToFeed(fedThrough..<end) {
                guard let message = recording.message(atEntry: index) else { continue }
                cabled.reader.arrive(message)
                if case .camera(let sample) = message {
                    let picture = try #require(video.buffer(at: frame))
                    own.sensors.take(picture: picture, camera: sample)
                } else if case .state = message {
                    // The phone's own answer; a device on the phone gives its own.
                } else {
                    own.sensors.take(message)
                }
            }
            fedThrough = end

            let fromRecording = try #require(recorded.latestCamera)
            let fromCable = try #require(cabled.latestCamera)
            let fromPhone = try #require(own.device.latestCamera)
            for other in [fromCable, fromPhone] {
                #expect(simd_equal(other.pose, fromRecording.pose), "frame \(frame)")
                #expect(other.intrinsics == fromRecording.intrinsics, "frame \(frame)")
                #expect(other.isTracked == fromRecording.isTracked)
                #expect(other.timestamp == fromRecording.timestamp)
                #expect(other.isMirrored == fromRecording.isMirrored)
            }
            #expect(own.device.reader.latestCamera == recorded.reader.latestCamera)
            #expect(own.device.reader.latestLight == recorded.reader.latestLight)
            #expect(cabled.reader.latestLight == recorded.reader.latestLight)
            #expect(recorded.reader.latestLight?.ambientIntensity == 800 + Float(frame) * 25)

            let surfaces = recorded.planes.planes.map(\.id)
            #expect(own.device.planes.planes.map(\.id) == surfaces)
            #expect(cabled.planes.planes.map(\.id) == surfaces)
            if frame >= 2 {
                #expect(surfaces.count == 3)
                sawSurfaces = true
            }

            // The picture: what the in-process device stands upright from the
            // sensor's frame is the recording's own upright frame.
            let sensed = try #require(video.buffer(at: frame))
            let upright = try #require(converter.upright(sensed, quarterTurnsCW: Int(turns)))
            let recordingsOwn = try #require(video.uprightBuffer(at: frame))
            #expect(CVPixelBufferGetWidth(upright) == CVPixelBufferGetWidth(recordingsOwn))
            #expect(CVPixelBufferGetHeight(upright) == CVPixelBufferGetHeight(recordingsOwn))
            #expect(bytes(of: upright) == bytes(of: recordingsOwn), "frame \(frame)")
            #expect(own.device.latestCamera?.picture != nil)
            #expect(own.device.latestCamera?.pictureSize == fromRecording.pictureSize)
        }
        #expect(sawSurfaces)
        #expect(own.device.latestState?.mode == .room)
    }

    /// A sketch draws the same frame from the phone's own sensors as it draws
    /// from a recording of them: the same pixels on the canvas, and the room's
    /// marked points on the same places.
    @Test func aSketchDrawsTheSamePictureFromThePhoneAsFromARecording() async throws {
        let turns: UInt8 = 1
        let made = try await SyntheticRecording.write(named: "own-drawn", width: 240, height: 320,
                                                      frames: 6, quarterTurnsCW: turns)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let recorded = PhoneDevice(playing: recording)
        recording.pause()
        let own = ownDevice(.world)
        own.device.start()
        let video = try #require(PhoneRecordingVideo(
            url: made.folder.appendingPathComponent(PhoneRecordingFile.videoName),
            quarterTurnsCW: Int(turns)))

        let fromRecording = RoomProbe(reading: recorded, width: 240, height: 320)
        let fromPhone = RoomProbe(reading: own.device, width: 240, height: 320)
        var compared = 0
        for frame in [0, 3, 5] {
            recording.seek(toFrame: frame)
            let expected = try OllinApp.image(of: fromRecording, frame: 0)

            let sample = try #require(recorded.reader.latestCamera)
            own.sensors.take(picture: try #require(video.buffer(at: frame)), camera: sample)
            let drawn = try OllinApp.image(of: fromPhone, frame: 0)

            #expect(fromPhone.seenTime == fromRecording.seenTime)
            #expect(fromPhone.seenTime == made.time(of: frame))
            #expect(fromPhone.pins == fromRecording.pins)
            let a = bytes(of: drawn), b = bytes(of: expected)
            #expect(!a.isEmpty && a.count == b.count)
            #expect(a == b, "frame \(frame)")
            // And it is a picture, not two blank canvases agreeing.
            #expect(Set(a).count > 8)
            compared += 1
        }
        #expect(compared == 3)
    }

    // MARK: The picture, from a camera's own frame

    /// A frame as a camera delivers it (brightness and color in two planes, in
    /// the sensor's orientation) comes out BGRA, the right way up for each
    /// hold, in its own colors.
    @Test(arguments: [0, 1, 2, 3])
    func aCamerasFrameIsStoodUprightInItsOwnColors(turns: Int) throws {
        let width = 64, height = 48
        let quarters: [(r: Double, g: Double, b: Double)] = [
            (200, 60, 50),      // top left
            (60, 180, 70),      // top right
            (50, 70, 200),      // bottom left
            (220, 220, 220),    // bottom right
        ]
        let frame = try #require(cameraFrame(width: width, height: height, quarters: quarters))
        let upright = try #require(PhonePictureConverter().upright(frame, quarterTurnsCW: turns))
        #expect(CVPixelBufferGetPixelFormatType(upright) == kCVPixelFormatType_32BGRA)
        let sideways = turns % 2 == 1
        let w = sideways ? height : width, h = sideways ? width : height
        #expect(CVPixelBufferGetWidth(upright) == w)
        #expect(CVPixelBufferGetHeight(upright) == h)

        // Where each quarter of the sensor's frame stands after `turns` quarter
        // turns clockwise, as (column, row) of the middle of a quarter.
        func middle(ofQuarter index: Int) -> (x: Int, y: Int) {
            let sx = index % 2 == 0 ? width / 4 : width * 3 / 4
            let sy = index < 2 ? height / 4 : height * 3 / 4
            switch turns {
            case 1: return (height - 1 - sy, sx)
            case 2: return (width - 1 - sx, height - 1 - sy)
            case 3: return (sy, width - 1 - sx)
            default: return (sx, sy)
            }
        }
        let pixels = bytes(of: upright)
        for (index, color) in quarters.enumerated() {
            let at = middle(ofQuarter: index)
            let i = (at.y * w + at.x) * 4
            let blue = Double(pixels[i]), green = Double(pixels[i + 1]), red = Double(pixels[i + 2])
            #expect(abs(red - color.r) <= 6 && abs(green - color.g) <= 6 && abs(blue - color.b) <= 6,
                    "quarter \(index) at \(turns) turns read (\(red), \(green), \(blue)), wanted \(color)")
        }
    }

    /// A frame that is already upright BGRA is the picture as it is: nothing
    /// is copied.
    @Test func anUprightPictureIsHandedBackAsItIs() throws {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()] as CFDictionary, &made)
        let picture = try #require(made)
        let upright = try #require(PhonePictureConverter().upright(picture, quarterTurnsCW: 0))
        #expect(upright === picture)
        #expect(try #require(PhonePictureConverter().upright(picture, quarterTurnsCW: 4)) === picture)
    }

    // MARK: A mode is a session of its own

    /// A new mode starts the room over, so what the last one read is forgotten
    /// with it, and asking for the mode that is running does nothing.
    @Test func aNewModeForgetsWhatTheLastOneRead() throws {
        let own = ownDevice(.room)
        own.device.start()
        #expect(own.driver.log == ["start Room"])

        own.sensors.take(picture: try plainFrame(), camera: frameSample(at: 10))
        for surface in SyntheticRecording.surfaces(at: 10) { own.sensors.take(surface) }
        #expect(own.device.planes.count == 3)
        #expect(own.device.latestCamera != nil)

        own.device.use(.room)
        #expect(own.driver.log == ["start Room"])
        #expect(own.device.planes.count == 3)

        own.device.use(.face)
        #expect(own.driver.log == ["start Room", "run Face"])
        #expect(own.device.planes.count == 0)
        #expect(own.device.latestCamera == nil)
        #expect(own.device.latestState?.mode == .face)
        #expect(!own.device.isLive)

        // A face session is a mirror, and the camera says so once it arrives.
        own.sensors.take(picture: try plainFrame(), camera: frameSample(at: 20))
        #expect(own.device.latestCamera?.isMirrored == true)
    }

    /// A mode asked for before `start()` is the one `start()` runs, and with no
    /// mode asked for no camera starts.
    @Test func startRunsTheModeThatWasAskedFor() {
        let unasked = ownDevice(nil)
        unasked.device.start()
        #expect(unasked.driver.log == ["start nothing"])
        #expect(unasked.device.latestState == nil)
        #expect(unasked.device.waitingMessage == "Call use(_:) to choose what the phone reads.")
        unasked.device.use(.hands)
        #expect(unasked.driver.log == ["start nothing", "run Hands"])

        let asked = ownDevice(.markers)
        #expect(asked.driver.log.isEmpty)
        #expect(asked.device.waitingMessage == "Call start() to read the phone's sensors.")
        asked.device.start()
        asked.device.start()
        #expect(asked.driver.log == ["start Markers"])
        asked.device.stop()
        #expect(asked.driver.log == ["start Markers", "stop"])
    }

    // MARK: Live, and not

    /// A device on the phone is live while its sensors report, and stops being
    /// live when they have said nothing for a second, which is how a session
    /// the system interrupted is told.
    @Test func liveMeansTheSensorsAreReporting() throws {
        let own = ownDevice(.room)
        #expect(!own.sensors.isDelivering(now: 100))
        // Nothing is taken before the device is started.
        own.sensors.take(picture: try plainFrame(), camera: frameSample(at: 1), now: 100)
        #expect(!own.sensors.isDelivering(now: 100))
        #expect(own.device.latestCamera == nil)

        own.device.start()
        #expect(!own.sensors.isDelivering(now: 100))
        own.sensors.take(picture: try plainFrame(), camera: frameSample(at: 1), now: 100)
        #expect(own.sensors.isDelivering(now: 100))
        #expect(own.sensors.isDelivering(now: 100 + PhoneOwnSensors.deliversFor))
        #expect(!own.sensors.isDelivering(now: 100 + PhoneOwnSensors.deliversFor + 0.01))

        // The phone's motion alone is a report.
        let motion = PhoneMotionSample(attitude: SIMD4<Float>(0, 0, 0, 1), gravity: SIMD3<Float>(0, -1, 0),
                                       rotationRate: .zero, userAcceleration: .zero, timestamp: 5)
        own.sensors.take(.motion(motion), now: 200)
        #expect(own.sensors.isDelivering(now: 200.5))
        #expect(own.device.latestMotion != nil)

        own.device.stop()
        #expect(!own.sensors.isDelivering(now: 200.5))
        // The last record stays readable, without its picture.
        #expect(own.device.latestCamera != nil)
        #expect(own.device.latestCamera?.picture == nil)
    }

    // MARK: What went wrong, and what the phone cannot do

    /// A session that fails says why, where a sketch reads it, until a frame
    /// arrives again.
    @Test func aFailureIsReadableUntilAFrameArrives() throws {
        let own = ownDevice(.world)
        own.device.start()
        #expect(own.device.lastError == nil)
        #expect(own.device.waitingMessage == "Starting the phone's sensors…")

        own.sensors.failed("The camera is not available. Another app may be using it.")
        #expect(own.device.lastError == "The camera is not available. Another app may be using it.")
        #expect(own.device.waitingMessage == "The camera is not available. Another app may be using it.")
        #expect(own.device.latestState?.statusMessage == "The camera is not available. Another app may be using it.")

        own.sensors.take(picture: try plainFrame(), camera: frameSample(at: 3))
        #expect(own.device.lastError == nil)
    }

    /// A mode the hardware cannot run is said, the way the capture app says it
    /// to a sketch on the cable.
    @Test func aModeThePhoneCannotRunSaysSo() {
        let own = ownDevice(nil)
        own.driver.supported = [.wand]
        own.device.use(.world)
        own.device.start()
        #expect(own.device.latestState?.mode == .world)
        #expect(own.device.latestState?.isSupported == false)
        #expect(own.device.latestState?.statusMessage == "This device has no LiDAR for depth.")
        #expect(own.device.waitingMessage == "This device has no LiDAR for depth.")

        own.device.use(.wand)
        #expect(own.device.latestState?.isSupported == true)
        #expect(own.device.waitingMessage == "Starting the phone's sensors…")

        // The two modes that are the capture app's own screen.
        own.device.use(.touch)
        #expect(own.device.latestState?.isSupported == false)
        #expect(own.device.waitingMessage.hasPrefix("Touch mode is the capture app's screen."))
    }

    /// Every mode has a sentence for running and one for not, and no two modes
    /// that can run share the first.
    @Test func everyModeHasItsSentences() {
        var running: Set<String> = []
        for mode in PhoneCaptureMode.allCases {
            let can = PhoneOwnSensors.status(for: mode, isSupported: true)
            let cannot = PhoneOwnSensors.status(for: mode, isSupported: false)
            #expect(!can.isEmpty && !cannot.isEmpty)
            #expect(can.hasSuffix("."), "\(mode.title): \(can)")
            #expect(cannot.hasSuffix("."), "\(mode.title): \(cannot)")
            if mode != .touch && mode != .sketch {
                #expect(can != cannot)
                #expect(running.insert(can).inserted, "\(mode.title) shares its sentence")
            }
        }
    }

    // MARK: Markers

    /// The references a sketch declares go to the readers once, and what the
    /// phone makes of them comes back in the state, as it does on the cable.
    @Test func declaredReferencesReachTheReadersAndTheState() throws {
        let own = ownDevice(.markers)
        own.device.start()
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
        let poster = PhoneReference(name: "poster", kind: .image, printedWidth: 0.3, contents: png)
        own.device.look(for: [poster])
        own.device.look(for: [poster])
        #expect(own.driver.log == ["start Markers", "look for 1"])

        own.sensors.libraryChanged(count: 1, isDeclared: true, notes: ["poster is too plain to find"])
        let state = try #require(own.device.latestState)
        #expect(state.mode == .markers)
        #expect(state.referenceCount == 1)
        #expect(state.referencesAreDeclared)
        #expect(state.notes == ["poster is too plain to find"])
    }

    // MARK: The viewfinder's own call

    /// `show(_:)` puts a sketch on the phone's screen. A sketch that runs on
    /// the phone is there already, so the call sends nothing and dials nothing,
    /// starts the device, leaves the mode alone, and says the sketch is showing.
    @Test func showingASketchThatIsOnThePhoneSendsNothing() {
        let asked = ownDevice(.room)
        let screen = asked.device.show(RoomProbe())
        #expect(asked.driver.log == ["start Room"])
        #expect(screen.isShowing)
        #expect(screen.phase == .publishing)
        #expect(!screen.sender.isConnected && !screen.sender.isReady)
        #expect(!screen.wantsRenderedTexture)
        screen.beforeDraw(RoomProbe())
        #expect(!screen.sender.isConnected)
        screen.stop()
        #expect(!screen.isShowing)
        #expect(screen.phase == .stopped)

        // With no mode asked for, none is asked for on its behalf: Sketch mode
        // is the capture app's, and the phone has no such screen to switch to.
        let unasked = ownDevice(nil)
        unasked.device.show(RoomProbe())
        #expect(unasked.driver.log == ["start nothing"])
        #expect(unasked.device.latestState == nil)
    }

    // MARK: Which device is which

    /// On a Mac a plain device is the phone on the cable, and one that plays a
    /// recording is neither.
    @Test func onAMacTheDeviceIsTheCable() async throws {
        #expect(!PhoneDevice().readsOwnSensors)
        #expect(ownDevice().device.readsOwnSensors)
        let made = try await SyntheticRecording.write(named: "own-which", frames: 2)
        defer { made.remove() }
        #expect(!PhoneDevice(playing: try PhoneRecording(path: made.folder.path)).readsOwnSensors)
    }
}
}
