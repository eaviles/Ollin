import Testing
import CoreGraphics
import Foundation
import simd
import Ollin
@testable import OllinPhone

/// Plays a Face recording the way a sketch does: the picture, the camera that
/// took it, and then whatever a test draws on the face it shows.
private final class FaceProbe: Sketch {
    var device: PhoneDevice?
    var canvas = (width: 540, height: 720)
    var showsPicture = true
    var seenFrame: Int?
    var view: PhoneCamera?
    var face: PhoneFace?
    /// Every expression event drained so far, in order.
    var events: [PhoneExpressionEvent] = []
    var showing: [PhoneExpression: Bool] = [:]
    /// What a test draws, handed the frame's camera and its face.
    var scene: (FaceProbe, PhoneCamera, PhoneFace) -> Void = { _, _, _ in }

    convenience init(playing recording: PhoneRecording, width: Int, height: Int) {
        self.init()
        device = PhoneDevice(playing: recording)
        canvas = (width, height)
    }

    override var canvasSize: CanvasSize { .size(canvas.width, canvas.height) }

    override func setup() { device?.start() }

    override func draw() {
        background(.black)
        guard let device, let view = device.latestCamera else {
            seenFrame = nil
            return
        }
        if showsPicture { drawPhonePicture(view) }
        camera(view)
        seenFrame = view.frameIndex
        self.view = view
        events += device.expressions.events()
        for expression in PhoneExpression.common { showing[expression] = device.expressions.isShowing(expression) }
        face = device.latestFace
        guard let face else { return }
        noStroke()
        fill(.white)
        scene(self, view, face)
    }
}

/// An image that is clear but for a dot on each of the head's marked spots,
/// in the mark's own color: paint for the face, laid by texture coordinate.
@MainActor
private func dotPaint(side: Int = 512, shift: Vector2 = .zero) -> Image {
    var bytes = [UInt8](repeating: 0, count: side * side * 4)
    for entry in SyntheticHead.marks {
        let cx = (entry.coordinate.x + shift.x) * Double(side), cy = (entry.coordinate.y + shift.y) * Double(side)
        let c = entry.mark.color
        // A circle on the skin, not in the image: the coordinates run further
        // across the face than down it for the same distance on the skin.
        let rx = 0.036 * Double(side), ry = 0.028 * Double(side)
        for y in max(0, Int(cy - ry) - 1)..<min(side, Int(cy + ry) + 2) {
            for x in max(0, Int(cx - rx) - 1)..<min(side, Int(cx + rx) + 2)
            where pow((Double(x) + 0.5 - cx) / rx, 2) + pow((Double(y) + 0.5 - cy) / ry, 2) < 1 {
                let i = (y * side + x) * 4
                bytes[i] = UInt8(c.red * 255); bytes[i + 1] = UInt8(c.green * 255)
                bytes[i + 2] = UInt8(c.blue * 255); bytes[i + 3] = 255
            }
        }
    }
    let data = CFDataCreate(nil, bytes, bytes.count)!
    return Image(cgImage: CGImage(
        width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false,
        intent: .defaultIntent)!)
}

/// How many pixels of two frames differ at all.
private func differing(_ a: CGImage, _ b: CGImage) -> Int {
    func bytes(_ image: CGImage) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &buffer, width: image.width, height: image.height,
                                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }
    let pa = bytes(a), pb = bytes(b)
    var count = 0
    for i in stride(from: 0, to: min(pa.count, pb.count), by: 4)
    where pa[i] != pb[i] || pa[i + 1] != pb[i + 1] || pa[i + 2] != pb[i + 2] { count += 1 }
    return count
}

/// Faces out of a recording, proved on the synthetic head: a mannequin's head
/// in the synthetic room, turning and nodding before a camera held at arm's
/// length, recorded the way a phone in Face mode records one.
///
/// It renders and decodes video, so it sits inside `PhoneMediaTests` with the
/// recording's own suite.
extension PhoneMediaTests {
@MainActor
@Suite struct PhoneFaceRecordingTests {

    /// The frame's place for a spot of skin, by the head's formula, the
    /// head's stated pose, and the pinhole rule written out in the room.
    private static func expected(_ uv: Vector2, lift: Double = 0, frame: Int,
                                 in made: SyntheticRecording) -> Vector2 {
        let jaw = SyntheticHead.expression(at: frame, of: made.frames).jaw
        let patch = SyntheticHead.patch(at: uv, jaw: jaw)
        return made.room.pixel(of: SyntheticHead.world(patch.origin + patch.normal * lift,
                                                       at: frame, of: made.frames), at: frame)
    }

    // MARK: Paint that follows the skin

    /// Paint laid by the face's texture coordinates stays on its spot of skin
    /// while the head turns, nods, and opens its mouth. Both sides are held to
    /// one truth, the head's own formula: each painted dot lands within a
    /// pixel of where the formula puts its spot, and the mark the recording's
    /// picture shows on that spot is within a pixel of the same place. (The
    /// picture's mark stands a hair off the skin so that it draws cleanly,
    /// which is why the two are not laid over each other directly: at a slant
    /// that hair is most of a pixel.)
    @Test func paintStaysOnItsSpotOfSkinAcrossAHeadTurn() async throws {
        let made = try await SyntheticRecording.writeFace(named: "paint", width: 540, height: 720,
                                                          frames: 24, showsMarks: true)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 540, height: 720)
        recording.pause()
        let paint = dotPaint()

        var checked = 0, worstFormula = 0.0, worstPicture = 0.0, worstMark = 0.0
        for frame in 0..<made.frames {
            recording.seek(toFrame: frame)
            // The picture alone: where the recording shows each mark.
            probe.showsPicture = true
            probe.scene = { _, _, _ in }
            let picture = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            #expect(probe.seenFrame == frame)
            // The paint alone, on black: where each painted dot lands.
            probe.showsPicture = false
            probe.scene = { s, _, face in
                s.withFace(face) {
                    s.occluding { s.drawMesh(face.occluder()) }
                    s.painted(with: paint) { s.drawMesh(face.mesh()) }
                }
            }
            let painted = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))

            for entry in SyntheticHead.marks {
                let spot = Self.expected(entry.coordinate, frame: frame, in: made)
                let dot = painted.center(of: entry.mark)
                let mark = picture.center(of: entry.mark)
                // A spot turned nearly edge-on shows too few pixels to place.
                guard dot.count > 60, mark.count > 60 else { continue }
                // The picture's mark lies a hair off the skin, so it is held
                // to that place.
                let lifted = Self.expected(entry.coordinate, lift: SyntheticHead.markLift, frame: frame, in: made)
                worstFormula = max(worstFormula, dot.point.distance(to: spot))
                worstPicture = max(worstPicture, dot.point.distance(to: mark.point))
                worstMark = max(worstMark, mark.point.distance(to: lifted))
                #expect(dot.point.distance(to: spot) < 1.0,
                        "frame \(frame) \(entry.coordinate): painted at \(dot.point), the skin is at \(spot)")
                #expect(mark.point.distance(to: lifted) < 1.0,
                        "frame \(frame) \(entry.coordinate): the picture's mark at \(mark.point), its place \(lifted)")
                checked += 1
            }
        }
        #expect(checked > made.frames * 3, "the turn keeps the marks in view (\(checked) checks)")
        #expect(worstPicture < 2.0, "and so the paint is on the pictured mark, to within the hair it stands off")
        print("paint on the skin: worst \(worstFormula) px off the formula; the picture's marks worst \(worstMark) px off it; paint against mark \(worstPicture) px; \(checked) checks")
    }

    /// The plant: paint on a head that is held still while the pictured head
    /// turns slides off the skin, and so does paint laid a twentieth of the
    /// image to one side. The turn has to be large enough for the test above
    /// to tell paint that follows from paint that does not.
    @Test func paintThatDoesNotFollowSlidesOffTheSkin() async throws {
        let made = try await SyntheticRecording.writeFace(named: "slide", width: 540, height: 720, frames: 24)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 540, height: 720)
        probe.showsPicture = false
        recording.pause()
        let paint = dotPaint(), shifted = dotPaint(shift: Vector2(0.05, 0))
        recording.seek(toFrame: 0)
        _ = try OllinApp.image(of: probe, frame: 0)
        let frozen = try #require(probe.face)

        var worstFrozen = 0.0, worstShifted = 0.0
        for frame in 0..<made.frames {
            recording.seek(toFrame: frame)
            probe.scene = { s, _, _ in
                s.withFace(frozen) { s.painted(with: paint) { s.drawMesh(frozen.mesh()) } }
            }
            let held = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            probe.scene = { s, _, face in
                s.withFace(face) { s.painted(with: shifted) { s.drawMesh(face.mesh()) } }
            }
            let aside = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            for entry in SyntheticHead.marks {
                let spot = Self.expected(entry.coordinate, frame: frame, in: made)
                let a = held.center(of: entry.mark), b = aside.center(of: entry.mark)
                if a.count > 60 { worstFrozen = max(worstFrozen, a.point.distance(to: spot)) }
                if b.count > 60 { worstShifted = max(worstShifted, b.point.distance(to: spot)) }
            }
        }
        #expect(worstFrozen > 12, "paint on a head held still is \(worstFrozen) px off the turning skin")
        #expect(worstShifted > 5, "paint laid aside is \(worstShifted) px off its spot")
    }

    // MARK: The head hides what goes behind it

    @Test func theHeadHidesWhatGoesBehindItAndNothingInFrontOfIt() async throws {
        let made = try await SyntheticRecording.writeFace(named: "hides", width: 540, height: 720, frames: 24)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 540, height: 720)
        recording.pause()
        let magenta = Color(red: 1, green: 0, blue: 1)
        func ball(_ s: FaceProbe, at place: Vector3, radius: Double) {
            s.noLights()
            s.fill(magenta)
            s.withState { s.translate(place); s.drawSphere(radius: radius) }
        }

        // Frame 0: the head faces the camera. A ball behind the middle of the
        // head is hidden whole, and the picture shows through untouched.
        recording.seek(toFrame: 0)
        probe.scene = { _, _, _ in }
        let plain = try OllinApp.image(of: probe, frame: 0)
        probe.scene = { s, _, face in s.withFace(face) { ball(s, at: Vector3(0, 0.03, -0.2), radius: 0.03) } }
        let unhidden = try OllinApp.image(of: probe, frame: 0)
        #expect(differing(plain, unhidden) > 800, "with nothing said about the head, the ball draws over it")
        probe.scene = { s, _, face in
            s.withFace(face) {
                s.occluding { s.drawMesh(face.occluder()) }
                ball(s, at: Vector3(0, 0.03, -0.2), radius: 0.03)
            }
        }
        let hidden = try OllinApp.image(of: probe, frame: 0)
        #expect(differing(plain, hidden) == 0, "behind the head the ball is hidden and the picture is untouched")

        // A ball in front of the face is whole.
        probe.scene = { s, _, face in s.withFace(face) { ball(s, at: Vector3(0, 0, 0.16), radius: 0.02) } }
        let free = try OllinApp.image(of: probe, frame: 0)
        probe.scene = { s, _, face in
            s.withFace(face) {
                s.occluding { s.drawMesh(face.occluder()) }
                ball(s, at: Vector3(0, 0, 0.16), radius: 0.02)
            }
        }
        let inFront = try OllinApp.image(of: probe, frame: 0)
        #expect(differing(free, inFront) == 0, "in front of the face the ball is whole")
        #expect(differing(plain, free) > 300)
    }

    /// What the rest of the head is for. A ball behind the crown: part of it
    /// rises over the head and shows, and the rest is behind the head. The
    /// face's mesh stops at the forehead, so alone it hides only what is
    /// behind the face. With the rest of the head behind the mesh, most of
    /// what the pictured head covers is hidden, and never a pixel more than
    /// the pictured head covers.
    @Test func theRestOfTheHeadHidesWhatTheFacesMeshCannot() async throws {
        let frames = 24
        let made = try await SyntheticRecording.writeFace(named: "crown", width: 540, height: 720, frames: frames)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 540, height: 720)
        probe.showsPicture = false
        recording.pause()
        let mask = SyntheticRoom(width: 540, height: 720, frames: frames)
        mask.showsHead = true
        mask.facesHead = true
        mask.isLoop = true
        mask.showsHeadMask = true
        let magenta = SyntheticRoom.marks[0]
        func ball(_ s: FaceProbe) {
            s.noLights()
            s.fill(magenta.color)
            s.withState { s.translate(0, 0.13, -0.16); s.drawSphere(radius: 0.05, segments: 48, rings: 24) }
        }

        for frame in [0, 6, 18] {
            recording.seek(toFrame: frame)
            mask.walkFrame = frame
            let head = try #require(RecordingPixels(try OllinApp.image(of: mask, frame: 0)))
            probe.scene = { s, _, face in s.withFace(face) { ball(s) } }
            let bare = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            probe.scene = { s, _, face in
                s.withFace(face) { s.occluding { s.drawMesh(face.mesh()) }; ball(s) }
            }
            let faceOnly = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            probe.scene = { s, _, face in
                s.withFace(face) { s.occluding { s.drawMesh(face.occluder()) }; ball(s) }
            }
            let wholeHead = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))

            // What a real head would leave showing: the ball's pixels that lie
            // off the pictured head.
            var all = 0, offTheHead = 0
            for y in 0..<bare.height {
                for x in 0..<bare.width where magenta.matches(bare.channel(0, x, y), bare.channel(1, x, y),
                                                               bare.channel(2, x, y)) {
                    all += 1
                    if head.channel(0, x, y) < 128 { offTheHead += 1 }
                }
            }
            let behind = all - offTheHead
            let leftByFace = faceOnly.center(of: magenta).count - offTheHead
            let leftByHead = wholeHead.center(of: magenta).count - offTheHead
            #expect(behind > 2500, "frame \(frame): a good part of the ball is behind the head (\(behind) of \(all))")
            #expect(leftByFace > behind / 3,
                    "frame \(frame): the face's mesh alone leaves \(leftByFace) of \(behind) showing through the head")
            #expect(leftByHead >= -40, "frame \(frame): it hides nothing the head does not (\(leftByHead))")
            #expect(leftByHead < leftByFace / 3,
                    "frame \(frame): the rest of the head hides most of that (\(leftByHead) left of \(leftByFace))")
        }
    }

    /// The shape that stands in for the rest of the head hides nothing a head
    /// would not: drawn where it stands, it covers no pixel outside the
    /// pictured head's own outline.
    @Test func theOccluderStaysInsideTheHeadsOutline() async throws {
        let frames = 24
        let made = try await SyntheticRecording.writeFace(named: "outline", width: 540, height: 720, frames: frames)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 540, height: 720)
        probe.showsPicture = false
        probe.scene = { s, _, face in
            s.noLights()
            s.fill(.white)
            s.withFace(face) { s.drawMesh(face.occluder()) }
        }
        recording.pause()
        let mask = SyntheticRoom(width: 540, height: 720, frames: frames)
        mask.showsHead = true
        mask.facesHead = true
        mask.isLoop = true
        mask.showsHeadMask = true

        for frame in [0, 3, 6, 9, 12, 15, 18, 21] {
            recording.seek(toFrame: frame)
            let drawn = try #require(RecordingPixels(try OllinApp.image(of: probe, frame: 0)))
            mask.walkFrame = frame
            let head = try #require(RecordingPixels(try OllinApp.image(of: mask, frame: 0)))
            var covered = 0, outside = 0
            for y in 1..<(drawn.height - 1) {
                for x in 1..<(drawn.width - 1) where drawn.channel(0, x, y) > 128 {
                    covered += 1
                    // Inside the head's outline, or on its edge: some pixel
                    // of the three by three about it is the head's.
                    var onHead = false
                    for dy in -1...1 { for dx in -1...1 where head.channel(0, x + dx, y + dy) > 64 { onHead = true } }
                    if !onHead { outside += 1 }
                }
            }
            #expect(covered > 20_000, "frame \(frame): the occluder is on the canvas (\(covered) pixels)")
            #expect(outside == 0, "frame \(frame): \(outside) of its pixels lie outside the head")
        }
    }

    // MARK: Expressions as events

    @Test func whatTheFaceDoesInARecordingArrivesOncePerTimeItHappens() async throws {
        let frames = 72
        let made = try await SyntheticRecording.writeFace(named: "blink", width: 270, height: 360, frames: frames)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let probe = FaceProbe(playing: recording, width: 270, height: 360)
        recording.pause()

        // The first frame each thing is at or past the level it begins at, by
        // the head's own formula.
        func firstFrame(_ level: (Int) -> Double, reaching bar: Double) -> Int? {
            (0..<frames).first { level($0) >= bar }
        }
        let blinkAt = try #require(firstFrame({ SyntheticHead.expression(at: $0, of: frames).blink }, reaching: 0.6))
        let mouthAt = try #require(firstFrame({ SyntheticHead.expression(at: $0, of: frames).jaw }, reaching: 0.35))
        let smileAt = try #require(firstFrame({ SyntheticHead.expression(at: $0, of: frames).smile }, reaching: 0.5))
        #expect(smileAt < blinkAt && blinkAt < mouthAt, "the loop's own order: a smile, a blink, the mouth")

        func play() throws -> [(name: String, frame: Int, time: Double)] {
            probe.events = []
            var heard: [(String, Int, Double)] = []
            var shut: [Int] = []
            for frame in 0..<frames {
                recording.seek(toFrame: frame)
                let before = probe.events.count
                _ = try OllinApp.image(of: probe, frame: 0)
                for event in probe.events[before...] { heard.append((event.expression.name, frame, event.time)) }
                if probe.showing[.blink] == true { shut.append(frame) }
            }
            // The eyes read as shut on the frames the lids are down and no other.
            #expect(shut.first == blinkAt && shut.count >= 2 && shut.count <= 6, "shut on \(shut)")
            #expect(shut == Array(shut[0]...shut[shut.count - 1]), "and on one stretch of frames")
            return heard
        }
        let first = try play()
        #expect(first.map(\.name) == ["smile", "blink", "mouthOpen"],
                "one of each: the lids lowered partway past the middle are no blink (\(first))")
        #expect(first.map(\.frame) == [smileAt, blinkAt, mouthAt])
        for event in first { #expect(event.time == made.time(of: event.frame)) }
        #expect(probe.events.allSatisfy { $0.face.meshPoints.count == (SyntheticHead.columns + 1) * (SyntheticHead.rows + 1) },
                "an event carries the face that did it")

        // The recording starts over: the same events on the same frames.
        let second = try play()
        #expect(second.map(\.name) == first.map(\.name) && second.map(\.frame) == first.map(\.frame))

        // Played two frames at a step, as a sketch slower than the recording
        // plays it, nothing is missed.
        probe.events = []
        for frame in stride(from: 0, to: frames, by: 2) {
            recording.seek(toFrame: frame)
            _ = try OllinApp.image(of: probe, frame: 0)
        }
        #expect(probe.events.map(\.expression.name) == ["smile", "blink", "mouthOpen"])
    }

    // MARK: The cable reads what the recording does

    /// The messages a recording holds, taken off the wire's own bytes and
    /// handed to a device the way the cable's reader hands them over, leave
    /// the device reading what the recording's player reads on every frame:
    /// the face, the camera, and the events.
    @Test func theCableReadsTheFramesTheRecordingDoes() async throws {
        let frames = 36
        let made = try await SyntheticRecording.writeFace(named: "cable", width: 270, height: 360, frames: frames)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        let played = PhoneDevice(playing: recording)
        played.start()
        recording.pause()
        let cable = PhoneDevice(cameraConnect: { _ in throw CancellationError() })
        // On the cable the phone says which mode it is in when it connects.
        cable.reader.arrive(try #require(roundTrip(.state(PhoneStateSample(timestamp: 0, mode: .face)))))

        var fed = 0, playedEvents: [PhoneExpressionEvent] = [], cableEvents: [PhoneExpressionEvent] = []
        for frame in 0..<frames {
            recording.seek(toFrame: frame)
            played.advance(to: 0)
            let end = recording.entryEnd(forFrame: frame)
            for entry in fed..<end {
                let message = try #require(recording.message(atEntry: entry))
                cable.reader.arrive(try #require(roundTrip(message)))
            }
            fed = end
            playedEvents += played.expressions.events()
            cableEvents += cable.expressions.events()

            #expect(cable.reader.latestFaces == played.reader.latestFaces, "frame \(frame): the same face")
            let a = try #require(cable.latestCamera), b = try #require(played.latestCamera)
            #expect(a.pose == b.pose && a.timestamp == b.timestamp, "frame \(frame): the same camera")
            #expect(a.isMirrored && b.isMirrored, "and both say the picture is a mirror")
            let onCable = try #require(cable.latestFace), inFile = try #require(played.latestFace)
            let spot = Vector2(0.5, 0.14)
            #expect(onCable.worldSurface(at: spot) == inFile.worldSurface(at: spot))
            // And the frame read by its number, with no device, is the same face.
            let byNumber = try #require(try recording.faces(at: frame).first)
            #expect(byNumber.meshPoints == inFile.meshPoints && byNumber.headPosition == inFile.headPosition
                    && byNumber.blendShapes == inFile.blendShapes, "frame \(frame): faces(at:) reads the frame's face")
        }
        #expect(playedEvents.count >= 2, "the stretch holds a smile and a blink (\(playedEvents.map(\.expression.name)))")
        #expect(cableEvents.map(\.expression) == playedEvents.map(\.expression))
        #expect(cableEvents.map(\.time) == playedEvents.map(\.time))
        #expect(throws: PhoneRecordingError.self) { try recording.faces(at: frames) }
        // A recording made in another mode holds no face on any frame.
        let room = try await SyntheticRecording.write(named: "faceless", width: 240, height: 180, frames: 3)
        defer { room.remove() }
        #expect(try PhoneRecording(path: room.folder.path).faces(at: 2).isEmpty)
    }

    // MARK: A mirror, and said so

    @Test func aFaceRecordingSaysItIsAMirror() async throws {
        let made = try await SyntheticRecording.writeFace(named: "mirror", width: 180, height: 240, frames: 4)
        defer { made.remove() }
        let recording = try PhoneRecording(path: made.folder.path)
        #expect(recording.mode == .face && recording.isMirrored)
        #expect(try recording.camera(at: 2).isMirrored)
        let device = PhoneDevice(playing: recording)
        device.start()
        device.advance(to: 0)
        #expect(device.latestCamera?.isMirrored == true)

        // The file says so in words a person can read.
        let json = made.folder.appendingPathComponent(PhoneRecordingFile.descriptionName)
        var description = try PhoneRecordingDescription.read(from: json)
        #expect(description.isMirrored == true)
        #expect(String(decoding: try Data(contentsOf: json), as: UTF8.self).contains("\"isMirrored\" : true"))
        // A recording made before the file said it is answered from its mode.
        description.isMirrored = nil
        try description.write(to: json)
        #expect(try PhoneRecording(path: made.folder.path).isMirrored)

        // The rear camera's recording is no mirror, and its file does not bring it up.
        let room = try await SyntheticRecording.write(named: "plain", width: 240, height: 180, frames: 4)
        defer { room.remove() }
        let plain = try PhoneRecording(path: room.folder.path)
        #expect(!plain.isMirrored)
        #expect(try !plain.camera(at: 1).isMirrored)
        let said = try Data(contentsOf: room.folder.appendingPathComponent(PhoneRecordingFile.descriptionName))
        #expect(!String(decoding: said, as: UTF8.self).contains("isMirrored"))
    }

    @Test func onTheCableTheModeSaysWhetherThePictureIsAMirror() throws {
        let device = PhoneDevice(cameraConnect: { _ in throw CancellationError() })
        let camera = PhoneCameraSample(isTracked: true, timestamp: 1, frameIndex: 0, imageWidth: 640,
                                       imageHeight: 480, fx: 500, fy: 500, cx: 320, cy: 240,
                                       transform: matrix_identity_float4x4)
        device.reader.arrive(.camera(camera))
        #expect(device.latestCamera?.isMirrored == false, "before the phone has said its mode")
        device.reader.arrive(.state(PhoneStateSample(timestamp: 1, mode: .face)))
        #expect(device.latestCamera?.isMirrored == true)
        device.reader.arrive(.state(PhoneStateSample(timestamp: 2, mode: .world)))
        #expect(device.latestCamera?.isMirrored == false)
        #expect(PhoneCaptureMode.allCases.filter(\.isMirrored) == [.face, .selfie])
    }

    // MARK: A recording for the bundled example

    /// Writes the recording the face example plays: the head with no marks,
    /// four seconds that loop. Run it with `OLLIN_WRITE_FACE_RECORDING` naming
    /// the folder to write. Like the other bundled recordings, it is made
    /// here so the example and the tests read one head.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OLLIN_WRITE_FACE_RECORDING"] != nil,
                   "set OLLIN_WRITE_FACE_RECORDING to a folder to write the example's recording"))
    func writesTheExamplesRecording() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["OLLIN_WRITE_FACE_RECORDING"])
        let folder = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: folder)
        let made = try await SyntheticRecording.writeFace(named: "example", width: 540, height: 720,
                                                          frames: 120, to: folder)
        let recording = try PhoneRecording(path: made.folder.path)
        #expect(recording.frameCount == 120 && recording.isMirrored && recording.droppedFrameCount == 0)
    }
}
}
