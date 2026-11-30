import CoreGraphics
import CoreVideo
import Foundation
import Testing
import simd
import Ollin
@testable import OllinPhone

/// The recording's writer as a phone runs it: live, with a camera that does
/// not wait. What a recording starts with, what it names when it loses a
/// frame, and what it leaves behind when it never took one.
///
/// None of these reads a clock. A frame is offered, and the writer is drained
/// before the next wherever the test needs the writer to have kept up, so a
/// busy machine cannot make a frame late.
///
/// It writes video with the media engine, so it sits inside `PhoneMediaTests`
/// with the other suites that do.
extension PhoneMediaTests {
@MainActor
@Suite struct PhoneRecordingWriterTests {

    /// A small plain picture, as the BGRA buffer a video writer takes.
    private static func picture(_ shade: UInt8) -> CVPixelBuffer {
        let width = 160, height = 120
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * stride + x * 4
                base[i] = shade; base[i + 1] = UInt8(truncatingIfNeeded: x + Int(shade))
                base[i + 2] = UInt8(truncatingIfNeeded: y); base[i + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func camera(at time: Double) -> PhoneCameraSample {
        PhoneCameraSample(isTracked: true, timestamp: time, frameIndex: 0, imageWidth: 160, imageHeight: 120,
                          fx: 140, fy: 140, cx: 80, cy: 60, transform: matrix_identity_float4x4,
                          quarterTurnsCW: 0)
    }

    private static func folder(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-writer-\(name)-\(UUID().uuidString)")
            .appendingPathExtension(PhoneRecordingFile.folderExtension)
    }

    /// The capture time of the `k`th frame offered, a thirtieth of a second apart.
    private static func time(_ k: Int) -> Double { 500 + Double(k) / 30 }

    // MARK: The start

    /// A live recording whose video takes a third of a second to open loses no
    /// frame to the opening: the frames offered during it are before the
    /// recording, and every frame after its first is there.
    ///
    /// The plant this is checked against is the old writer, which opened the
    /// video inside the first frame's own write: it kept frame 0 and the three
    /// allowed to wait, and counted every other frame of the opening dropped.
    @Test func aLiveRecordingStartsWhole() async throws {
        let folder = Self.folder("whole")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try PhoneRecordingWriter(folder: folder, mode: .world, quarterTurnsCW: 0, device: "Test",
                                              framesPerSecond: 30, bitRate: 400_000,
                                              plantedOpeningDelay: 0.35)
        // Nine frames in a row, as a camera delivers them while the video opens.
        let during = 9, after = 20
        for k in 0..<during { writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k))) }
        await writer.drain()
        // Then twenty the writer is given time for, one by one.
        for k in during..<(during + after) {
            writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
            await writer.drain()
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        let saved = try await writer.finish()

        #expect(saved.droppedFrames == 0, "frames were dropped at the start: \(saved.dropped ?? [])")
        #expect(saved.dropped == nil)
        // The twenty are all there. A machine that stalled the test for a third
        // of a second between two of the first nine could keep some of those
        // too, and they would be contiguous with the rest.
        #expect(saved.frameCount >= after && saved.frameCount < during + after)

        let recording = try PhoneRecording(folder: folder)
        #expect(recording.droppedFrameCount == 0)
        #expect(recording.droppedFrames.isEmpty)
        for k in 1..<recording.frameCount {
            let step = try recording.time(at: k) - recording.time(at: k - 1)
            #expect(abs(step - 1.0 / 30) < 0.002, "a hole between frames \(k - 1) and \(k): \(step) s")
        }
    }

    // MARK: A dropped frame

    /// A frame the writer could not take is named: when it was captured, and
    /// why. Here the writer is held up by forty blocks of a room handed over
    /// at once, and eight pictures arrive behind them: three may wait, the
    /// rest are dropped for the writer being behind.
    @Test func aDroppedFrameIsNamed() async throws {
        let folder = Self.folder("named")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try PhoneRecordingWriter(folder: folder, mode: .room, quarterTurnsCW: 0, device: "Test",
                                              framesPerSecond: 30, bitRate: 400_000)
        // Open the video and take four frames, one by one.
        writer.append(picture: Self.picture(0), camera: Self.camera(at: Self.time(0)))
        await writer.drain()
        for k in 1...4 {
            writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
            await writer.drain()
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        // Hold the writer up, then offer eight pictures behind the hold.
        let block = Self.bigBlock()
        for _ in 0..<40 { writer.append(.sceneMesh(block), at: Self.time(4)) }
        let offered = Array(5..<13)
        for k in offered { writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k))) }
        await writer.drain()
        try await Task.sleep(nanoseconds: 20_000_000)
        // One more that the video refuses for its time.
        writer.append(picture: Self.picture(99), camera: Self.camera(at: Self.time(3)))
        await writer.drain()
        let saved = try await writer.finish()

        let recording = try PhoneRecording(folder: folder)
        let behind = recording.droppedFrames.filter { $0.reason == .writerBehind }
        let stale = recording.droppedFrames.filter { $0.reason == .timeNotLater }
        #expect(!behind.isEmpty, "no frame was dropped behind forty blocks")
        #expect(stale.count == 1)
        #expect(recording.droppedFrameCount == recording.droppedFrames.count)
        #expect(recording.droppedFrameCount == saved.droppedFrames)

        // Every picture offered behind the hold is in the recording or named,
        // and never both.
        let first = Self.time(1)
        let kept = Set(try (0..<recording.frameCount).map { Int((try recording.time(at: $0) * 30).rounded()) })
        let named = Set(behind.map { Int(($0.time * 30).rounded()) })
        for k in offered {
            let step = Int(((Self.time(k) - first) * 30).rounded())
            #expect(kept.contains(step) != named.contains(step), "frame \(k) is in both places or in neither")
        }
        #expect(kept.count + named.count == 4 + offered.count)
        // The names are in time's order, and say what each reason is.
        #expect(recording.droppedFrames.map(\.time) == recording.droppedFrames.map(\.time).sorted())
        #expect("\(PhoneRecording.DroppedFrame.Reason.writerBehind)" == "the recorder was behind")
        #expect("\(PhoneRecording.DroppedFrame.Reason(rawValue: "somethingNew"))" == "somethingNew")
    }

    /// A block of a room near the size limit a message may have.
    private static func bigBlock() -> PhoneSceneMeshSample {
        let count = 20_000
        var vertices = [SIMD3<Float>]()
        vertices.reserveCapacity(count)
        var state: UInt64 = 7
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            vertices.append(SIMD3<Float>(Float(state >> 40 & 1023) / 512, Float(state >> 30 & 1023) / 512,
                                         Float(state >> 20 & 1023) / 512))
        }
        var indices = [UInt32]()
        indices.reserveCapacity(count * 3)
        for i in 0..<(count * 3) { indices.append(UInt32((i * 7919) % count)) }
        return PhoneSceneMeshSample(isTracked: true, timestamp: 0, id: UUID(), scan: 1, isRemoved: false,
                                    transform: matrix_identity_float4x4, vertices: vertices, normals: vertices,
                                    triangleIndices: indices,
                                    surfaces: [PhoneSurface](repeating: .wall, count: count))
    }

    /// A message too long for any reader to take is left out, so the records
    /// after it still read. Written, it would end the recording at that record
    /// for every reader.
    @Test func aMessageOverTheLimitIsLeftOut() async throws {
        let folder = Self.folder("limit")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try PhoneRecordingWriter(folder: folder, mode: .room, quarterTurnsCW: 0, device: "Test",
                                              framesPerSecond: 30, isRealTime: false, bitRate: 400_000)
        var tooBig = Self.bigBlock()
        tooBig.vertices += tooBig.vertices
        tooBig.normals = tooBig.vertices
        #expect(PhoneWire.encode(.sceneMesh(tooBig)).count > PhoneRecordingFile.maxFrameBytes)
        for k in 0..<3 {
            writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
            if k == 1 { writer.append(.sceneMesh(tooBig), at: Self.time(k)) }
        }
        _ = try await writer.finish()
        let recording = try PhoneRecording(folder: folder)
        #expect(recording.frameCount == 3)
    }

    // MARK: Depth, stored lighter

    /// A depth map shaped like a room, with a depth sensor's noise: a wall at
    /// an angle, a floor, a box, and noise that grows with distance.
    private static func roomDepth(noiseMillimeters: Float, seed: UInt64) -> [Float] {
        var depth = [Float](repeating: 0, count: 256 * 192)
        var state = seed
        func unit() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(state >> 40) / Float(1 << 24)
        }
        for y in 0..<192 {
            for x in 0..<256 {
                let u = (Float(x) - 128) / 210, v = (Float(y) - 96) / 210
                var z = 2.6 / (1 + 0.35 * u)
                if v > 0.12 { z = min(z, 1.4 / v) }
                if abs(u - 0.2) < 0.18, abs(v + 0.05) < 0.2 { z = min(z, 1.3 + 0.2 * u) }
                let bell = (unit() + unit() + unit() + unit() - 2) * 1.73
                depth[y * 256 + x] = z + bell * noiseMillimeters / 1000 * z
            }
        }
        return depth
    }

    /// A depth map comes back from a recording within half a millimeter, with
    /// everything else in its frame bit for bit, and weighs under a third of
    /// what the same map weighs stored as the floats the cable carries.
    @Test func aDepthMapIsStoredLighterAndReadsBackWithinHalfAMillimeter() throws {
        var depth = Self.roomDepth(noiseMillimeters: 2, seed: 11)
        // The samples with nothing to say, and the ends of what a count holds.
        depth[0] = 0; depth[1] = -.infinity; depth[2] = .nan; depth[3] = -1; depth[4] = .infinity
        depth[5] = 70; depth[6] = 65.535; depth[7] = 0.000_3; depth[8] = 0.000_6; depth[9] = 65.4
        var confidence = [UInt8](repeating: 2, count: depth.count)
        for i in stride(from: 0, to: confidence.count, by: 37) { confidence[i] = UInt8(i % 3) }
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4<Float>(0.123_456_7, -1.5, 2.25, 1)
        let sample = PhoneDepthSample(
            isTracked: true, timestamp: 12_345.678_9, depthWidth: 256, depthHeight: 192,
            fx: 211.3, fy: 211.9, cx: 127.4, cy: 95.6, cameraTransform: transform,
            colorJPEG: Data([0xFF, 0xD8, 0xFF, 0xD9]), depth: depth, confidence: confidence)

        let record = try #require(PhoneRecordingStream.record(time: 7, message: .depth(sample)))
        let header = try #require(PhoneRecordingStream.recordHeader(in: record, at: 0))
        #expect(header.isPackedDepth)
        #expect(header.kind == PhoneMessageKind.depth.rawValue)
        guard case .depth(let back)? = PhoneRecordingStream.message(of: header, in: record, at: 0) else {
            Issue.record("the packed depth frame did not read back")
            return
        }

        // The depths: within half a millimeter up to what a count holds.
        #expect(back.depth.count == depth.count)
        // Half a millimeter, and the last digit a float of that size has: the
        // count is rounded from a float and read back into one.
        var worst: Float = 0, worstOver: Float = 0
        for (index, (stored, read)) in zip(depth, back.depth).enumerated() where index > 9 {
            let off = abs(stored - read)
            worst = max(worst, off)
            worstOver = max(worstOver, off - 0.000_5 - 2 * stored.ulp)
        }
        #expect(worstOver <= 0, "a depth came back \(worst * 1000) mm off")
        #expect(worst > 0.000_4, "the room's depths were all on whole millimeters, which tests nothing")
        #expect(Array(back.depth[0...4]) == [0, 0, 0, 0, 0])
        #expect(back.depth[5] == 65.535 && back.depth[6] == 65.535)
        #expect(back.depth[7] == 0 && back.depth[8] == 0.001)
        #expect(abs(back.depth[9] - 65.4) <= 0.000_51)

        // The rest of the frame, bit for bit, and no picture: the video has it.
        var rest = back
        rest.depth = depth
        var expected = sample
        expected.colorJPEG = Data()
        #expect(rest == expected)

        // The cable's own frame for the same map, stored as a recording
        // stores any other message.
        let asFloats = PhoneRecordingStream.record(time: 7, frame: PhoneWire.encode(.depth(expected)))
        #expect(record.count * 3 < asFloats.count,
                "packed \(record.count) bytes against \(asFloats.count) as floats")

        // And the frame a reader asks for is the cable's, decoded the cable's way.
        let frame = try #require(PhoneRecordingStream.frame(of: header, in: record, at: 0))
        #expect(PhoneRecordingStream.message(fromFrame: frame) == .depth(back))
    }

    /// Packed bytes that are not a depth frame read as nothing, whatever they
    /// claim: a count longer than the bytes, a frame length past the end, an
    /// unknown packing, a body cut anywhere.
    @Test func brokenPackedDepthNeverTraps() throws {
        let sample = PhoneDepthSample(
            isTracked: true, timestamp: 1, depthWidth: 16, depthHeight: 12, fx: 10, fy: 10, cx: 8, cy: 6,
            cameraTransform: matrix_identity_float4x4, colorJPEG: Data(),
            depth: (0..<192).map { 1 + Float($0) * 0.01 }, confidence: nil)
        let body = try #require(PhoneDepthPacking.body(for: sample))
        #expect(PhoneDepthPacking.sample(from: body) != nil)
        for cut in 0..<body.count { #expect(PhoneDepthPacking.sample(from: body.prefix(cut)) == nil) }
        #expect(PhoneDepthPacking.sample(from: body + Data([0])) == nil)
        // Every length field and the scheme, turned to its worst: the frame's
        // length, the count of samples, and the grid's two sides.
        let frameLength = Int(body[0]) | Int(body[1]) << 8
        let fields = 4 + frameLength
        for field in [0, fields, fields + 4, fields + 8] {
            for worst: [UInt8] in [[0xFF, 0xFF, 0xFF, 0xFF], [0xFF, 0xFF, 0xFF, 0x7F], [0, 0, 0, 0x80]] {
                var broken = body
                broken.replaceSubrange(field ..< field + 4, with: worst)
                #expect(PhoneDepthPacking.sample(from: broken) == nil)
            }
        }
        // A grid smaller than its samples is the wire's own rule, and reads.
        var narrow = body
        narrow.replaceSubrange((fields + 4) ..< (fields + 8), with: [8, 0, 0, 0])
        #expect(PhoneDepthPacking.sample(from: narrow)?.depthWidth == 8)
        var unknown = body
        unknown[fields + 12] = 9
        #expect(PhoneDepthPacking.sample(from: unknown) == nil)
    }

    // MARK: A start that fails

    /// A recording that ends before any frame says so in a sentence and leaves
    /// no folder behind.
    @Test func aRecordingWithNoFrameLeavesNothing() async throws {
        let folder = Self.folder("none")
        let writer = try PhoneRecordingWriter(folder: folder, mode: .world, quarterTurnsCW: 0, device: "Test")
        #expect(FileManager.default.fileExists(atPath: folder.path))
        // A message alone makes no recording.
        writer.append(.light(PhoneLightSample(timestamp: 1, ambientIntensity: 900, colorTemperature: 5000)), at: 1)
        do {
            _ = try await writer.finish()
            Issue.record("a recording with no frame finished as if it held one")
        } catch let error as PhoneRecordingWriteError {
            #expect("\(error)" == "Nothing was recorded: the camera delivered no picture.")
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// A recording whose video would not open says why and leaves no folder:
    /// the frames offered after the failure are not recorded, so there is
    /// nothing to play.
    @Test func aVideoThatWillNotOpenLeavesNothing() async throws {
        let folder = Self.folder("refused")
        let writer = try PhoneRecordingWriter(folder: folder, mode: .world, quarterTurnsCW: 0, device: "Test")
        // Take the place the video would be written to, so it cannot be made.
        let video = folder.appendingPathComponent(PhoneRecordingFile.videoName)
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: false)
        for k in 0..<6 {
            writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
            await writer.drain()
        }
        do {
            _ = try await writer.finish()
            Issue.record("a recording whose video never opened finished")
        } catch let error as PhoneRecordingWriteError {
            guard case .video = error else {
                Issue.record("the failure was \(error), not the video's")
                return
            }
            #expect("\(error)".hasPrefix("The recording's video could not be written: "))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    /// The folders an app stopped before its first frame left behind are
    /// removed, and no recording that holds a frame is touched.
    @Test func emptyRecordingsAreSweptAndOthersKept() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-writer-sweep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String) throws -> PhoneRecordingWriter {
            try PhoneRecordingWriter(
                folder: root.appendingPathComponent(name).appendingPathExtension(PhoneRecordingFile.folderExtension),
                mode: .world, quarterTurnsCW: 0, device: "Test", isRealTime: false, bitRate: 400_000)
        }
        // Never given a frame and never closed: what a stopped app leaves.
        let empty = try make("Empty")
        // Given frames and never closed: plays as far as it goes.
        let stopped = try make("Stopped")
        // Closed properly.
        let whole = try make("Whole")
        for k in 0..<3 {
            stopped.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
            whole.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
        }
        await empty.drain()
        await stopped.drain()
        _ = try await whole.finish()
        try Data("notes".utf8).write(to: root.appendingPathComponent("Notes.txt"))

        #expect(PhoneRecordingFile.removeEmptyRecordings(in: root) == 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        #expect(left == ["Notes.txt", "Stopped.ollinrecording", "Whole.ollinrecording"])
        #expect(PhoneRecordingFile.removeEmptyRecordings(in: root) == 0)
    }

    // MARK: What stood before the first frame

    /// The light, the phone's state, and the room's surfaces as they stood
    /// when the recording began are in it from its first frame. Readings of
    /// frames it does not hold (a depth map) are not.
    @Test func whatStoodBeforeTheFirstFrameIsInIt() async throws {
        let folder = Self.folder("standing")
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try PhoneRecordingWriter(folder: folder, mode: .room, quarterTurnsCW: 0, device: "Test",
                                              framesPerSecond: 30, isRealTime: false, bitRate: 400_000)
        let surfaces = SyntheticRecording.surfaces(at: 1)
        guard case .plane(var floor) = surfaces[0], case .plane(let wall) = surfaces[1],
              case .plane(var table) = surfaces[2] else {
            Issue.record("the synthetic room's surfaces changed shape")
            return
        }
        // Before any frame: a light, then a brighter one; the three surfaces,
        // the floor again wider, and the table retired; a depth map.
        writer.append(.light(PhoneLightSample(timestamp: 1, ambientIntensity: 400, colorTemperature: 4000)), at: 0)
        writer.append(.light(PhoneLightSample(timestamp: 2, ambientIntensity: 900, colorTemperature: 5200)), at: 0)
        writer.append(.state(PhoneStateSample(timestamp: 2, mode: .room)), at: 0)
        for surface in surfaces { writer.append(surface, at: 0) }
        floor.width = 9
        writer.append(.plane(floor), at: 0)
        table.isRemoved = true
        writer.append(.plane(table), at: 0)
        writer.append(.depth(PhoneDepthSample(
            isTracked: true, timestamp: 2, depthWidth: 2, depthHeight: 2, fx: 1, fy: 1, cx: 1, cy: 1,
            cameraTransform: matrix_identity_float4x4, colorJPEG: Data(), depth: [1, 1, 1, 1], confidence: nil)),
                      at: 0)
        for k in 0..<4 {
            writer.append(picture: Self.picture(UInt8(k)), camera: Self.camera(at: Self.time(k)))
        }
        _ = try await writer.finish()

        // Off the file itself: every record sits at or after the first frame's
        // time, the camera's record first, and no depth map is among them.
        let stream = try Data(contentsOf: folder.appendingPathComponent(PhoneRecordingFile.streamName))
        let index = try PhoneRecording.index(stream, isFinished: true)
        #expect(index.entries.first?.header.kind == PhoneMessageKind.camera.rawValue)
        #expect(index.entries.allSatisfy { $0.header.time >= Self.time(0) })
        #expect(!index.entries.contains { $0.header.kind == PhoneMessageKind.depth.rawValue })
        let beforeSecondFrame = index.entries.prefix(index.frameEntry[1])
        #expect(beforeSecondFrame.filter { $0.header.kind == PhoneMessageKind.light.rawValue }.count == 1)
        #expect(beforeSecondFrame.filter { $0.header.kind == PhoneMessageKind.plane.rawValue }.count == 2)

        // And through a device, on the recording's first frame.
        let recording = try PhoneRecording(folder: folder)
        recording.pause()
        let device = PhoneDevice(playing: recording)
        device.start()
        device.advance(to: 0)
        #expect(device.latestCamera?.frameIndex == 0)
        #expect(device.latestLight?.lumens == 900)
        #expect(device.latestState?.mode == .room)
        #expect(device.planes.count == 2)
        #expect(device.planes.largest(of: .floor)?.width == 9)
        #expect(device.planes.largest(of: .wall)?.id == wall.id)
        #expect(device.planes.largest(of: .table) == nil)
    }
}
}
