import AVFoundation
import CoreGraphics
import ImageIO
import Testing
import OllinTestSupport
@testable import Ollin

/// The live recorder's timeline, checked without any audio hardware.
///
/// The property that matters is placement: a buffer lands at the sample its
/// host-clock stamp says, a hole between stamps becomes silence rather than a
/// slide, and what comes after a hole stays where it was played. Every test
/// drives the lane directly with synthetic stamps, so the checks are exact.
@Suite
struct AudioCaptureSinkTests {

    /// One frame per sample value makes misplacement visible as a value shift.
    private func ramp(_ count: Int, from start: Float = 1) -> [Float] {
        var samples = [Float](repeating: 0, count: count * 2)
        for f in 0..<count {
            samples[f * 2] = start + Float(f)
            samples[f * 2 + 1] = -(start + Float(f))
        }
        return samples
    }

    private func drained(_ sink: AudioCaptureSink, from: Int64, frames: Int) -> [Float] {
        var mix = [Float](repeating: 0, count: frames * 2)
        sink.mix(into: &mix, from: from, frames: frames)
        return mix
    }

    @Test func aBufferLandsWhereItsStampSays() {
        let sink = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 100)
        sink.ingest(ramp(10), frames: 10, atHostSeconds: 100.5)
        let mix = drained(sink, from: 0, frames: 1000)
        #expect(mix[499 * 2] == 0)
        #expect(mix[500 * 2] == 1)
        #expect(mix[509 * 2] == 10)
        #expect(mix[509 * 2 + 1] == -10)
        #expect(sink.framesReceived == 510)
    }

    @Test func jitterDefersToTheRunningCounter() {
        let sink = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 0)
        sink.ingest(ramp(10), frames: 10, atHostSeconds: 0)
        // Stamped 20 ms late, which is jitter, not a gap: the frames must
        // continue at sample 10, not open a hole at sample 30.
        sink.ingest(ramp(10, from: 11), frames: 10, atHostSeconds: 0.03)
        let mix = drained(sink, from: 0, frames: 40)
        #expect(mix[9 * 2] == 10)
        #expect(mix[10 * 2] == 11)
        #expect(mix[19 * 2] == 20)
        #expect(mix[20 * 2] == 0)
    }

    @Test func aRealGapBecomesSilenceAndNothingSlides() {
        let sink = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 0)
        sink.ingest(ramp(10), frames: 10, atHostSeconds: 0)
        // Stamped 500 ms on: a device that went away and came back. The sound
        // after the hole keeps its own time.
        sink.ingest(ramp(10, from: 100), frames: 10, atHostSeconds: 0.5)
        let mix = drained(sink, from: 0, frames: 600)
        #expect(mix[9 * 2] == 10)
        #expect(mix[250 * 2] == 0)
        #expect(mix[500 * 2] == 100)
        #expect(mix[509 * 2] == 109)
    }

    @Test func soundFromBeforeTheRecordingIsTrimmed() {
        let sink = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 10)
        // The buffer started 5 ms before the recording did; only the tail
        // from the start onward may land.
        sink.ingest(ramp(10), frames: 10, atHostSeconds: 9.995)
        let mix = drained(sink, from: 0, frames: 20)
        #expect(mix[0] == 6)
        #expect(mix[4 * 2] == 10)
        #expect(mix[5 * 2] == 0)
        #expect(sink.framesReceived == 5)
    }

    @Test func lanesSumIntoTheSameMix() {
        let one = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 0)
        let two = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 0)
        one.ingest(ramp(10), frames: 10, atHostSeconds: 0)
        two.ingest(ramp(10), frames: 10, atHostSeconds: 0.005)
        var mix = [Float](repeating: 0, count: 20 * 2)
        one.mix(into: &mix, from: 0, frames: 20)
        two.mix(into: &mix, from: 0, frames: 20)
        #expect(mix[0] == 1)
        #expect(mix[5 * 2] == 6 + 1)
        #expect(mix[14 * 2] == 10)
        #expect(mix[15 * 2] == 0)
    }

    @Test func aLaneNeverFedStaysSilent() {
        let sink = AudioCaptureSink(sampleRate: 1000, startHostSeconds: 0)
        let mix = drained(sink, from: 0, frames: 100)
        #expect(mix.allSatisfy { $0 == 0 })
    }
}

/// The recorder against a real writer: synthetic frames in, a playable movie
/// out. No audio device is touched (the sound lanes just run silent), so this
/// holds up under a loaded parallel test run.
@Suite
@MainActor
struct SessionRecorderWriterTests {

    private final class Still: Sketch {
        override var canvasSize: CanvasSize { .square(64) }
    }

    private func solidFrame(_ size: Int) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    @Test func aRecordingBecomesAPlayableMovie() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .sketch)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-recorder-test-\(UInt32.random(in: 0..<UInt32.max)).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        recorder.start(to: url)
        try #require(recorder.isRecording)
        #expect(sketch.isRecording)
        // The writer opens on its queue while the frames after the first wait
        // there, a few at most, and the rest are dropped by design (real time
        // never waits), so feed a healthy number *and* a healthy stretch of
        // clock. Under a loaded parallel test run the sleeps stretch; only the
        // floors matter, never a cap.
        let frame = solidFrame(64)
        var fed = 0
        for _ in 0..<1000 {
            if recorder.elapsed >= 0.6 && fed >= 30 { break }
            recorder.frameRendered(sketch, image: frame)
            fed += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        let saved: SessionRecorder.Destination? = await withCheckedContinuation { done in
            recorder.stop { done.resume(returning: $0) }
        }
        #expect(saved == .file(url.path))
        #expect(!recorder.isRecording)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        #expect(duration > 0.4)
        let video = try await asset.loadTracks(withMediaType: .video)
        try #require(video.count == 1)
        let size = try await video[0].load(.naturalSize)
        #expect(Int(size.width) == 64 && Int(size.height) == 64)
        // The sound lanes had nothing to say, and the track still exists and
        // spans the take: a synth that enters late lands mid-file, in sync.
        let audio = try await asset.loadTracks(withMediaType: .audio)
        try #require(audio.count == 1)
        let audioRange = try await audio[0].load(.timeRange)
        #expect(audioRange.duration.seconds > 0.2)
    }

    /// A slow gray gradient over three encoded codes on a wide-gamut canvas.
    private final class WideGradient: Sketch {
        override var colorOutput: ColorOutput { .wide }
        override var canvasSize: CanvasSize { .size(1024, 16) }
        override func draw() {
            background(.black)
            noStroke()
            for x in 0..<1024 {
                fill(Color(white: 0.200 + 0.012 * Double(x) / 1023))
                drawRect(Double(x), 0, 1, 16)
            }
        }
    }

    /// A recording of a wide window is dithered as it is quantized, as an
    /// export is: the gradient lands on hundreds of short runs in the take,
    /// where a conversion to eight bits left it three bands (measured
    /// 2026-10-11 on the export's wide clip, which took the same route).
    @Test(.enabled(if: Snapshot.hasMetal))
    func aWideTakeIsDithered() async throws {
        let sketch = WideGradient()
        let frame = try OllinApp.image(of: sketch)
        let recorder = SessionRecorder(audio: .none, codec: .proRes422)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-recorder-wide-\(UInt32.random(in: 0..<UInt32.max)).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        recorder.start(to: url)
        try #require(recorder.isRecording)
        var fed = 0
        for _ in 0..<1000 {
            if recorder.elapsed >= 0.4 && fed >= 20 { break }
            recorder.frameRendered(sketch, image: frame)
            fed += 1
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = await withCheckedContinuation { done in recorder.stop { done.resume(returning: $0) } }

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let still = try await generator.image(at: CMTime(value: 1, timescale: 10)).image
        let context = try #require(CGContext(data: nil, width: still.width, height: still.height,
                                             bitsPerComponent: 8, bytesPerRow: still.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(still, in: CGRect(x: 0, y: 0, width: still.width, height: still.height))
        let bytes = try #require(context.data).bindMemory(to: UInt8.self, capacity: still.width * still.height * 4)
        var runs = 1
        for x in 1..<still.width where bytes[(8 * still.width + x) * 4] != bytes[(8 * still.width + x - 1) * 4] {
            runs += 1
        }
        #expect(runs > 100, "the wide take's gradient lands on \(runs) runs")
    }

    @Test func aCanvasSizeChangeFinishesTheFileCleanly() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-recorder-size-\(UInt32.random(in: 0..<UInt32.max)).mov")
        defer { try? FileManager.default.removeItem(at: url) }

        recorder.start(to: url)
        try #require(recorder.isRecording)
        // Enough frames that some land after the writer has opened on its
        // queue (frames past the few that may wait are dropped by design; see
        // above).
        let frame = solidFrame(64)
        for _ in 0..<30 {
            recorder.frameRendered(sketch, image: frame)
            try await Task.sleep(for: .milliseconds(20))
        }
        // A swapped-in sketch rendering at another size must end the file,
        // not corrupt it.
        recorder.frameRendered(sketch, image: solidFrame(48))
        #expect(!recorder.isRecording)
        // The stop above finishes asynchronously; wait for a readable movie.
        var videoTracks = 0
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            let asset = AVURLAsset(url: url)
            if let tracks = try? await asset.loadTracks(withMediaType: .video),
               tracks.count == 1 {
                videoTracks = tracks.count
                break
            }
        }
        #expect(videoTracks == 1)
    }
}

/// A take started while the last one's file is still being finished.
///
/// `stop()` returns before the file is closed, since that happens on the
/// writer's queue, and a performer can press record again inside that window.
/// The old file's completion used to read the recorder's current `url` and
/// clear its current writer, both of which were the new take's by then: the
/// second take could never be stopped, and `isRecording` stayed true for good.
@Suite
@MainActor
struct SessionRecorderTakesTests {

    private final class Still: Sketch {
        override var canvasSize: CanvasSize { .square(64) }
    }

    private func solidFrame(_ size: Int) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()!
    }

    private func scratch(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-recorder-\(name)-\(UInt32.random(in: 0..<UInt32.max)).mov")
    }

    /// Feeds frames until the writer has had time to open and take some
    /// (frames past the few that may wait are dropped by design; see above).
    private func feed(_ recorder: SessionRecorder, _ sketch: Sketch, _ frame: CGImage) async throws {
        for _ in 0..<30 {
            recorder.frameRendered(sketch, image: frame)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Whether a readable movie with one video track appears at `url` within
    /// a couple of seconds: the finish is asynchronous.
    private func movieAppears(at url: URL) async throws -> Bool {
        for _ in 0..<100 {
            let asset = AVURLAsset(url: url)
            if let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.count == 1 {
                return true
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func aTakeStartedBeforeTheLastFileFinishesLandsBothFiles() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let first = scratch("first")
        let second = scratch("second")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let frame = solidFrame(64)

        recorder.start(to: first)
        try #require(recorder.isRecording)
        try await feed(recorder, sketch, frame)
        // Not awaited: the first file finishes on the writer's queue while the
        // second take begins.
        recorder.stop()
        recorder.start(to: second)
        try #require(recorder.isRecording)
        #expect(recorder.url == second)
        try await feed(recorder, sketch, frame)

        var saved: SessionRecorder.Destination??
        recorder.stop { saved = .some($0) }
        let finished = try await waitFor(timeout: 10) { saved }
        #expect(finished == .file(second.path))
        #expect(!recorder.isRecording)
        #expect(recorder.lastError == nil)
        #expect(recorder.phase == .idle)

        #expect(try await movieAppears(at: first), "the first take")
        #expect(try await movieAppears(at: second), "the second take")
    }

    /// The movie is the size of the frames it is handed, which is the
    /// runner's to decide: a canvas that follows the screen hands frames at
    /// the screen's size, never the size the sketch declared. A movie opened
    /// at the declared size took the first such frame for a canvas that had
    /// changed size and ended the take with nothing in it.
    @Test func aTakeIsTheSizeOfItsFrames() async throws {
        let sketch = Still()                       // declares 64 by 64
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = scratch("frames-size")
        defer { try? FileManager.default.removeItem(at: url) }

        recorder.start(to: url)
        try await feed(recorder, sketch, solidFrame(width: 96, height: 48))
        #expect(recorder.isRecording, "a frame at the screen's size is the take's own size")

        var saved: SessionRecorder.Destination??
        recorder.stop { saved = .some($0) }
        let finished = try await waitFor(timeout: 10) { saved }
        #expect(finished == .file(url.path))
        let video = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
        try #require(video.count == 1)
        let size = try await video[0].load(.naturalSize)
        #expect(Int(size.width) == 96 && Int(size.height) == 48)
    }

    /// A writer that falls behind costs frames, never memory. With its queue
    /// held still, the main thread hands it as many frames as its memory
    /// budget holds (eight at 2048 pixels square) and counts the rest as
    /// dropped, rather than piling up a copy of the whole picture for each;
    /// every frame handed over is in the file or the count.
    @Test func aWriterBehindCostsFramesNotMemory() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = scratch("behind")
        defer { try? FileManager.default.removeItem(at: url) }
        let side = 2048
        let frame = solidFrame(side)
        let mayWait = RecorderWriter.waitingBudget / (side * side * 4)
        try #require(mayWait == 8)
        let handed = mayWait + 4

        recorder.start(to: url)
        try #require(recorder.isRecording)
        recorder.writerQueue.suspend()
        for _ in 0..<handed {
            recorder.frameRendered(sketch, image: frame)
            try await Task.sleep(for: .milliseconds(2))
        }
        recorder.writerQueue.resume()
        let saved: SessionRecorder.Destination? = await withCheckedContinuation { done in
            recorder.stop { done.resume(returning: $0) }
        }
        #expect(saved == .file(url.path))
        let counts = try #require(recorder.lastTakeFrames)
        #expect(counts.written + counts.dropped == handed)
        #expect(counts.written >= 1 && counts.written <= mayWait,
                "\(counts.written) frames reached the file")
    }

    /// How many frames may wait is what the memory budget holds at the
    /// movie's size: eight at 2048 pixels square, ten at a phone's full
    /// screen, half as many for a wide frame's half floats, and never fewer
    /// than the renderer keeps in flight.
    @Test func theFramesThatMayWaitAreWhatTheBudgetHolds() throws {
        func limit(_ width: Int, _ height: Int, _ output: ColorOutput = .standard) throws -> Int {
            try #require(RecorderWriter(url: scratch("limit"), width: width, height: height, codec: .h264,
                                        output: output, withSound: false, startSeconds: 0)).maxWaitingFrames
        }
        #expect(try limit(2048, 2048) == 8)
        #expect(try limit(1206, 2622) == 10)
        #expect(try limit(2048, 2048, .wide) == 4)
        #expect(try limit(8192, 8192) == MetalRenderer.maxFramesInFlight)
    }

    /// A movie that cannot be opened ends the take at once, with the reason,
    /// rather than recording into nothing until the stop.
    @Test func aMovieThatCannotOpenEndsTheTake() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        recorder.start(to: URL(fileURLWithPath: "/dev/null/take.mov"))
        try #require(recorder.isRecording)
        recorder.frameRendered(sketch, image: solidFrame(64))
        for _ in 0..<500 where recorder.isRecording {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!recorder.isRecording)
        #expect(recorder.lastError?.contains("could not") == true, "\(recorder.lastError ?? "no reason")")
    }

    /// Whoever asks to be told when a take is kept is told, every time: at
    /// once, with nothing, when nothing was recording, so a host waiting on
    /// the answer to put its record button back is never left waiting.
    @Test func aStopWithNothingRecordingStillAnswers() {
        let sketch = Still()
        var answers: [SessionRecorder.Destination?] = []
        // No recorder at all.
        sketch.stopRecording { answers.append($0) }
        // A recorder that has never started.
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        recorder.stop { answers.append($0) }
        sketch.stopRecording { answers.append($0) }
        #expect(answers.count == 3)
        #expect(answers.allSatisfy { $0 == nil })
    }

    /// A take stopped before any frame arrived has no movie to finish: it
    /// says so, answers with nothing, and the next take starts as usual.
    @Test func aTakeWithNoFrameSaysSo() async throws {
        let sketch = Still()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        let url = scratch("no-frame")
        defer { try? FileManager.default.removeItem(at: url) }

        recorder.start(to: url)
        try #require(recorder.isRecording)
        var answer: SessionRecorder.Destination?? = .none
        recorder.stop { answer = .some($0) }
        #expect(answer == .some(nil))
        #expect(!recorder.isRecording)
        #expect(recorder.lastError?.contains("before a frame was drawn") == true)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        recorder.start(to: url)
        #expect(recorder.isRecording, "a take after an empty one starts")
        try await feed(recorder, sketch, solidFrame(64))
        var saved: SessionRecorder.Destination??
        recorder.stop { saved = .some($0) }
        #expect(try await waitFor(timeout: 10) { saved } == .file(url.path))
        #expect(recorder.lastError == nil, "a take kept well clears the last one's reason")
    }

    private func solidFrame(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(CGColor(red: 0.9, green: 0.4, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }
}

/// A still kept as a file: written in the format its path names, at the
/// frame's own size, and answered with where it went. The photo library's
/// half runs on a phone and is proven in the simulator.
@Suite
@MainActor
struct CaptureKeepingTests {

    private func frame(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @Test func aStillIsWrittenInTheFormatItsPathNames() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-stills-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let image = frame(width: 80, height: 40)
        for (name, type) in [("frame.png", "public.png"), ("frame.jpg", "public.jpeg"),
                             ("frame.heic", "public.heic"), ("frame.tiff", "public.tiff")] {
            let url = folder.appendingPathComponent("nested").appendingPathComponent(name)
            var kept: SessionRecorder.Destination??
            var problem: String?
            CaptureKeeping.keep(picture: image, as: .init(url: url, home: .file)) {
                kept = .some($0)
                problem = $1
            }
            let answer = try await waitFor(timeout: 10) { kept }
            #expect(answer == .file(url.path), "\(name)")
            #expect(problem == nil)
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            #expect(CGImageSourceGetType(source) as String? == type, "\(name)")
            let read = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(read.width == 80 && read.height == 40)
        }
    }

    /// A path whose extension names no picture format is refused with a
    /// sentence, rather than written as one format under another's name.
    @Test func aStillWithAnUnknownExtensionIsRefused() {
        let sketch = Sketch()
        let recorder = SessionRecorder(audio: .none)
        sketch.extend(recorder)
        recorder.setup(sketch)
        var answer: SessionRecorder.Destination?? = .none
        recorder.saveFrame(to: "/tmp/frame.webp") { answer = .some($0) }
        #expect(answer == .some(nil))
        #expect(recorder.lastError == "a frame is saved as .png, .jpg, .heic, or .tiff, and frame.webp is none of them")
        #expect(CaptureKeeping.picturePath(URL(fileURLWithPath: "/tmp/frame")).lastPathComponent == "frame.png")
    }

    /// Two captures in the same second are two files, never one written over.
    @Test func aTakenNameGetsACount() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ollin-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = CaptureKeeping.unused("Orbit 2026-12-04 at 10.00.00", "png", in: folder)
        #expect(first.lastPathComponent == "Orbit 2026-12-04 at 10.00.00.png")
        try Data().write(to: first)
        let second = CaptureKeeping.unused("Orbit 2026-12-04 at 10.00.00", "png", in: folder)
        #expect(second.lastPathComponent == "Orbit 2026-12-04 at 10.00.00 2.png")
    }

    /// A path a sketch names is read from the working directory on a Mac,
    /// as every path a sketch writes is.
    @Test func aRelativePathIsReadFromTheWorkingDirectory() {
        let url = CaptureKeeping.resolved("take.mov")
        #expect(url.path == (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent("take.mov"))
        #expect(CaptureKeeping.resolved("/tmp/take.mov").path == "/tmp/take.mov")
    }
}
